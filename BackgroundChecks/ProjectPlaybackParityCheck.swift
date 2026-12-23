import AppKit
import AVFoundation
@testable import Trimato

// File-only check. Pass a Buddy the Cat document and its stereo movie.
@main @MainActor struct ProjectPlaybackParityCheck {
	enum Failure: Error { case unreadable, timeout, stale }
	static func main() async {
		setbuf(stdout, nil)
		precondition(NSApp == nil)
		do { try await check() }
		catch { print("FAIL", error); exit(1) }
		precondition(NSApp == nil)
	}

	static func samples(_ asset: AVAsset, _ mix: AVAudioMix?) async throws -> [Float] {
		let reader = try AVAssetReader(asset: asset)
		let tracks = try await asset.loadTracks(withMediaType: .audio)
		let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
			AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
			AVLinearPCMBitDepthKey: 32, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
		output.audioMix = mix
		reader.add(output)
		guard reader.startReading() else { throw Failure.unreadable }
		var result = [Float]()
		while let sample = output.copyNextSampleBuffer() {
			guard let data = sample.dataBuffer else { throw Failure.unreadable }
			let offset = Int((sample.presentationTimeStamp.seconds * 48000).rounded()) * 2
			let length = data.dataLength
			guard offset >= 0, length == sample.numSamples * 8 else { throw Failure.unreadable }
			if result.count < offset + length / 4 {
				result.append(contentsOf: repeatElement(0, count: offset + length / 4 - result.count))
			}
			let status = result.withUnsafeMutableBytes {
				CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: $0.baseAddress!.advanced(by: offset * 4))
			}
			guard status == noErr else { throw Failure.unreadable }
		}
		guard reader.status == .completed else { throw reader.error ?? Failure.unreadable }
		return result
	}

	static func render(_ project: TrimatoProject, _ urls: [UUID: URL], preview: Bool) async throws -> [Float] {
		let result = try await ProjectCompositionBuilder.build(project: project, mediaURLs: urls,
			purpose: preview ? .preview : .finalExport, audioMode: preview ? .preserveSpatial : .highQualityStereo)
		defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
		return try await samples(result.playbackAsset, result.audioMix)
	}

	static func compare(_ a: [Float], _ b: [Float], _ label: String) throws {
		let errors = zip(a, b).map { abs($0 - $1) }
		let peak = errors.max() ?? 1
		print(label, "samples", a.count, b.count, "peak error", peak, "at", Double(errors.firstIndex(of: peak) ?? 0)/96000)
		if peak > 0 {
			print("Different samples", errors.filter { $0 > 0 }.count, "over 0.00001", errors.filter { $0 > 0.00001 }.count)
		}
		guard a.count == b.count, peak < 0.00001 else { throw Failure.stale }
	}

	static func check() async throws {
		guard CommandLine.arguments.count == 3 else { throw Failure.unreadable }
		let url = URL(fileURLWithPath: CommandLine.arguments[1])
		let project = try ProjectDocument.decodeProject(from: FileWrapper(url: url, options: .immediate))
		let urls = Dictionary(uniqueKeysWithValues: project.media.filter { !$0.originalPath.isEmpty }.map {
			($0.id, URL(fileURLWithPath: $0.originalPath))
		})
		let preview = try await render(project, urls, preview: true)
		let final = try await render(project, urls, preview: false)
		let movie = try await samples(AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[2])), nil)
		print("Stereo sample counts", preview.count, final.count, movie.count)
		try compare(preview, final, "Preview vs final")
		guard final.count >= 23 * 96000, movie.count >= 23 * 96000 else { throw Failure.stale }
		print("PASS preview and final mix")
		for (start, end) in [(0,2),(2,4),(5,8),(10,14),(19,21),(21,23)] {
			let span = (start * 96000)..<(end * 96000)
			func dot(_ a: [Float], _ b: [Float]) -> Double {
				span.reduce(0.0) { $0 + Double(a[$1]) * Double(b[$1]) }
			}
			let similarity = dot(preview, movie) / sqrt(dot(preview, preview) * dot(movie, movie))
			print("Movie correlation", start, end, similarity)
			guard similarity > 0.98 else { throw Failure.stale }
		}
		let player = ProjectPlayerViewModel()
		player.player.isMuted = true
		player.player.volume = 0
		var earlier = project
		earlier.tracks.removeAll { $0.name == "Audio Description" }
		player.prepare(project: earlier, mediaURLs: urls)
		try await ready(player)
		player.prepare(project: project, mediaURLs: urls, initialTime: ProjectTime(seconds: 10))
		player.togglePlayback()
		print("Old preview rate during rebuild", player.player.rate)
		guard player.player.rate == 0 else { player.player.pause(); throw Failure.stale }
		try await ready(player)
		guard player.player.rate == 1, player.player.currentTime().seconds >= 9.99 else { throw Failure.stale }
		player.player.pause()
		print("PASS queued playback started at 10 seconds")
		player.requestPreparation(project: earlier, mediaURLs: urls)
		player.pressK()
		player.pressK()
		await Task.yield()
		try await ready(player)
		guard player.player.rate == 0 else { throw Failure.stale }
		print("PASS second press cancelled playback")
		var changed = project
		guard let primary = changed.tracks.firstIndex(where: { $0.role == .primaryAudio }),
			!changed.tracks[primary].clips.isEmpty else { throw Failure.unreadable }
		changed.tracks[primary].clips[0].filters = []
		changed.tracks[primary].mix.volumeDB = -4
		changed.descriptionDucking.enabled = true
		player.prepare(project: changed, mediaURLs: urls)
		player.pressL()
		try await Task.sleep(for: .milliseconds(40))
		player.requestPreparation(project: earlier, mediaURLs: urls)
		player.requestPreparation(project: project, mediaURLs: urls)
		player.seek(to: ProjectTime(seconds: 11))
		try await ready(player)
		guard player.player.rate == 1, player.player.currentTime().seconds >= 10.99,
			let item = player.player.currentItem, item.status == .readyToPlay else { throw Failure.stale }
		player.player.pause()
		print("PASS rapid revisions and seek")
		let installed = try await samples(item.asset, item.audioMix)
		try compare(installed, final, "Installed vs final")
		print("PASS installed Editor mix matches export")

		player.prepare(project: changed, mediaURLs: urls)
		player.requestPreparation(project: project, mediaURLs: urls)
		player.togglePlayback()
		player.cancelPreparation()
		guard !player.isPreparing, !player.canControlPlayback, player.player.rate == 0 else { throw Failure.stale }
		player.prepare(project: changed, mediaURLs: urls)
		try await ready(player)
		guard player.player.rate == 0, let edited = player.player.currentItem else { throw Failure.stale }
		let mixed = try await samples(edited.asset, edited.audioMix)
		guard mixed != final else { throw Failure.stale }
		let changedExport = try await render(changed, urls, preview: false)
		try compare(mixed, changedExport, "Changed Editor vs export")
		for start in [10, 19, 21] {
			let region = (start * 96000)..<((start + 1) * 96000)
			guard mixed.count >= region.upperBound,
				mixed[region].contains(where: { abs($0) > 0.00001 }) else { throw Failure.stale }
		}
		let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
		defer { try? FileManager.default.removeItem(at: output) }
		try await ProjectExporter.export(project: changed, mediaURLs: urls, format: .wav24, to: output,
			audioMode: .highQualityStereo, progress: { _ in })
		let wav = try await samples(AVURLAsset(url: output), nil)
		let difference = zip(mixed, wav).map { abs($0 - $1) }.max() ?? 1
		print("Edited preview and WAV", mixed.count, wav.count, "peak difference", difference)
		// The audio-only writer pads the end to the picture duration. The
		// close-up camera audio ends just before the last video frame.
		let padding = wav.dropFirst(mixed.count).map { abs($0) }.max() ?? 0
		print("Padding peak", padding)
		guard mixed.count >= 23 * 96000, wav.count >= mixed.count,
			abs(Double(wav.count) / 96000 - project.duration.seconds) < 0.001,
			padding < 0.00001, difference < 0.00001 else { throw Failure.stale }
		print("PASS changed effects, level, ducking and cancelled rebuild")

		// Drive the document undo stack in memory. Send the revisions normally
		// observed by the Editor without constructing a window.
		let document = ProjectDocument(project: project)
		let controller = ProjectController(document: document)
		let history = UndoManager()
		history.groupsByEvent = false
		controller.installUndoManager(history)
		controller.installProjectPlayer(player)
		let clip = project.tracks[primary].clips[0]
		history.beginUndoGrouping()
		try controller.updateClipDraft(.timelineClip(clip.id), segments: clip.segments, audio: nil, filters: [])
		history.endUndoGrouping()
		let updated = controller.project
		guard updated != project, history.canUndo else { throw Failure.stale }
		player.prepare(project: updated, mediaURLs: urls)
		player.togglePlayback()
		history.undo()
		guard ProjectPreviewInput(controller.project) == ProjectPreviewInput(project) else { throw Failure.stale }
		player.requestPreparation(project: controller.project, mediaURLs: urls)
		history.redo()
		guard controller.project == updated else { throw Failure.stale }
		player.requestPreparation(project: controller.project, mediaURLs: urls)
		try await ready(player)
		guard player.player.rate == 1, let redone = player.player.currentItem else { throw Failure.stale }
		player.player.pause()
		let redoneSamples = try await samples(redone.asset, redone.audioMix)
		let expected = try await render(updated, urls, preview: false)
		try compare(redoneSamples, expected, "Redo during rebuild")
		print("PASS Undo and Redo during rebuild")
		player.requestPreparation(project: project, mediaURLs: urls)
		player.pressK()
		player.prepare(project: TrimatoProject(), mediaURLs: [:])
		guard player.player.currentItem == nil, player.player.rate == 0, !player.isPreparing else { throw Failure.stale }
		print("PASS clearing the project cancels queued playback")
	}

	static func ready(_ player: ProjectPlayerViewModel) async throws {
		try await Task.sleep(for: .milliseconds(60))
		let deadline = ContinuousClock.now + .seconds(90)
		while player.isPreparing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
		guard !player.isPreparing, player.hasPreparedPlayerItem else {
			print(player.errorMessage as Any)
			throw Failure.timeout
		}
	}
}
