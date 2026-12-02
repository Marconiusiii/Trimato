import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Trimato

@MainActor
struct FreezeFrameTests {
	@Test func linkedTracksShiftTogetherAndRoundTrip() throws {
		let source = asset(name: "Camera", seconds: 4, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		_ = try project.append(asset: source)
		let video = try #require(project.tracks.first { $0.role == .primaryVideo })
		let audioIndex = try #require(project.tracks.firstIndex { $0.role == .primaryAudio })
		project.tracks[audioIndex].clips[0].audioSettings.gainDecibels = -3
		let audio = project.tracks[audioIndex]
		let music = TimelineClip(assetID: source.id, name: "Music", segments: source.sourceEdit, timelineStart: time(2))
		let other = TimelineTrack(name: "Music", kind: .audio, clips: [music])
		project.tracks.append(other)
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1.5))
		let hold = still(seconds: 2.5)
		let id = try project.insertFreezeFrame(hold, at: request)

		let reloaded = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(project))
		let picture = try #require(reloaded.track(id: video.id)).sortedClips
		let sound = try #require(reloaded.track(id: audio.id)).sortedClips
		#expect(picture.map(\.timelineStart) == [0, 1.5, 4, 6.5].map(time))
		#expect(sound.map(\.timelineStart) == picture.map(\.timelineStart))
		#expect(picture[1].id == id)
		#expect(picture[1].duration == time(2.5))
		#expect(sound[1].duration == picture[1].duration)
		#expect(reloaded.asset(id: sound[1].assetID)?.generator?.kind == .silence)
		#expect(reloaded.asset(id: picture[1].assetID)?.projectRelativePath == hold.projectRelativePath)
		for index in picture.indices {
			#expect(picture[index].linkedClipID == sound[index].id)
			#expect(sound[index].linkedClipID == picture[index].id)
		}
		#expect(sound[0].audioSettings.gainDecibels == -3)
		#expect(sound[2].audioSettings.gainDecibels == -3)
		#expect(reloaded.track(id: other.id) == other)
	}

	@Test func nonmagneticTrackPreservesGapsAndSkipsEmptySplitAtClipStart() throws {
		let source = asset(name: "Camera", seconds: 2, video: true, audio: false)
		let first = TimelineClip(assetID: source.id, name: source.name, segments: source.sourceEdit, timelineStart: time(1))
		let second = TimelineClip(assetID: source.id, name: "Later", segments: source.sourceEdit, timelineStart: time(5))
		let video = TimelineTrack(name: "Video 2", kind: .video, clips: [first, second])
		var project = TrimatoProject()
		project.media = [source]
		project.tracks = [video]
		let request = FreezeFrameRequest(trackID: video.id, clip: first, time: time(1))
		try project.insertFreezeFrame(still(seconds: 0.75), at: request)
		let clips = try #require(project.track(id: video.id)).sortedClips
		#expect(clips.map(\.timelineStart) == [1, 1.75, 5.75].map(time))
		#expect(clips[1].id == first.id)
		#expect(project.tracks.count == 1)
	}

	@Test func staleRequestLeavesProjectIntact() throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let track = try #require(project.tracks.first { $0.kind == .video })
		let request = FreezeFrameRequest(trackID: track.id, clip: track.clips[0], time: time(1))
		project.tracks[0].clips[0].customName = "Changed"
		let before = project
		#expect(throws: ProjectTimelineError.clipNotFound) {
			try project.insertFreezeFrame(still(seconds: 1), at: request)
		}
		#expect(project == before)
	}

	@Test func undoAndRedoRestoreBothTracksTogether() throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let document = ProjectDocument(project: project)
		let controller = ProjectController(document: document)
		let undo = UndoManager()
		undo.groupsByEvent = false
		controller.installUndoManager(undo)
		let video = try #require(controller.project.tracks.first { $0.kind == .video })
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1))
		let before = controller.project

		undo.beginUndoGrouping()
		try controller.applyFreezeFrame(still(seconds: 1), at: request)
		undo.endUndoGrouping()
		let edited = controller.project
		#expect(undo.undoActionName == "Add Freeze Frame")
		#expect(controller.timelinePlayhead == request.time)
		undo.undo()
		#expect(controller.project == before)
		#expect(!undo.canUndo)
		undo.redo()
		#expect(controller.project == edited)
	}

	@Test func durationRequiresACompletePositiveNumber() {
		let decimal = 2.5.formatted(.number.precision(.fractionLength(1)))
		#expect(FreezeFrameRequest.duration(from: decimal) == time(2.5))
		for invalid in ["", "0", "-2", "0.001", "infinity", "2 seconds", "86401"] {
			#expect(FreezeFrameRequest.duration(from: invalid) == nil)
		}
	}

	@Test(arguments: [true, false], [true, false])
	func deletingAnOlderFreezeFrameAlsoDeletesSilence(magnetic: Bool, fromProjectSource: Bool) throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let index = try #require(project.tracks.firstIndex { $0.kind == .video })
		if !magnetic {
			project.tracks[index].role = .additional
			project.synchronizeTracksToLegacyTimeline()
		}
		let video = project.tracks[index]
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1))
		let hold = still(seconds: 0.5)
		let holdID = try project.insertFreezeFrame(hold, at: request)
		let silenceID = try #require(project.timelineClip(id: holdID)?.linkedClipID)
		let silenceAssetID = try #require(project.timelineClip(id: silenceID)?.assetID)
		var generator = GeneratorDefinition()
		generator.kind = .silence
		var standaloneSilence = generator.assetRecord()
		standaloneSilence.name = GeneratorSourceNaming.nextName(base: standaloneSilence.name,
			usedNames: GeneratorSourceNaming.usedNames(in: project))
		project.media.append(standaloneSilence)
		let saved = try ProjectDocument.decodeProject(from: ProjectDocument.packageWrapper(for: project))
		let controller = ProjectController(document: ProjectDocument(project: saved))
		let undo = UndoManager()
		undo.groupsByEvent = false
		controller.installUndoManager(undo)
		var confirmations: [String] = []
		let observer = UndoAnnouncements(manager: undo) { confirmations.append(String($0.characters)) }
		defer { withExtendedLifetime(observer) {} }

		undo.beginUndoGrouping()
		if fromProjectSource {
			controller.deleteSourceAsset(hold.id)
		} else {
			controller.deleteTimelineClip(id: holdID, selecting: .project)
		}
		undo.endUndoGrouping()
		let after = controller.project
		#expect((after.asset(id: hold.id) == nil) == fromProjectSource)
		#expect(after.timelineClip(id: holdID) == nil)
		#expect(after.timelineClip(id: silenceID) == nil)
		#expect(after.asset(id: silenceAssetID) == nil)
		let generators = try #require(ProjectSourceItem.hierarchy(for: after).children.first { $0.id == .generators(after.id) })
		#expect(generators.children.map(\.id) == [.asset(standaloneSilence.id)])
		let reopened = try ProjectDocument.decodeProject(from: ProjectDocument.packageWrapper(for: after))
		#expect(reopened.asset(id: silenceAssetID) == nil)
		let clips = try #require(after.track(id: video.id)).sortedClips
		#expect(clips.map(\.timelineStart) == [.zero, time(magnetic ? 1 : 1.5)])
		for clip in clips {
			let audioID = try #require(clip.linkedClipID)
			#expect(after.timelineClip(id: audioID)?.timelineStart == clip.timelineStart)
		}
		undo.undo()
		#expect(controller.project == saved)
		undo.redo()
		#expect(controller.project == after)
		#expect(confirmations == ["Undo Delete Freeze Frame", "Redo Delete Freeze Frame"])
	}

	@Test func deletingFreezeFramePreservesSilenceUsedByAnotherClip() throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let video = try #require(project.tracks.first { $0.kind == .video })
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1))
		let holdID = try project.insertFreezeFrame(still(seconds: 0.5), at: request)
		let silenceID = try #require(project.timelineClip(id: holdID)?.linkedClipID)
		let silence = try #require(project.timelineClip(id: silenceID))
		let copy = TimelineClip(assetID: silence.assetID, name: silence.name, segments: silence.segments)
		project.tracks.append(TimelineTrack(name: "Audio", kind: .audio, clips: [copy]))

		try project.removeTrackClip(id: holdID)

		#expect(project.timelineClip(id: silenceID) == nil)
		#expect(project.timelineClip(id: copy.id) == copy)
		#expect(project.asset(id: silence.assetID)?.generator?.kind == .silence)
	}

	@Test(arguments: [true, false], [true, false])
	func deletingSilenceSourceRemovesItsFreezeFrame(magnetic: Bool, reused: Bool) throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let index = try #require(project.tracks.firstIndex { $0.kind == .video })
		if !magnetic {
			project.tracks[index].role = .additional
			project.synchronizeTracksToLegacyTimeline()
		}
		let video = project.tracks[index]
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1))
		let hold = still(seconds: 0.5)
		let holdID = try project.insertFreezeFrame(hold, at: request)
		let silenceID = try #require(project.timelineClip(id: holdID)?.linkedClipID)
		let silence = try #require(project.timelineClip(id: silenceID))
		let copy = TimelineClip(assetID: silence.assetID, name: silence.name, segments: silence.segments)
		if reused {
			project.tracks.append(TimelineTrack(name: "Other Audio", kind: .audio, clips: [copy]))
		}
		var generator = GeneratorDefinition()
		generator.kind = .silence
		var standaloneSilence = generator.assetRecord()
		standaloneSilence.name = GeneratorSourceNaming.nextName(base: standaloneSilence.name,
			usedNames: GeneratorSourceNaming.usedNames(in: project))
		project.media.append(standaloneSilence)

		let controller = ProjectController(document: ProjectDocument(project: project))
		let before = controller.project
		let undo = UndoManager()
		undo.groupsByEvent = false
		controller.installUndoManager(undo)
		#expect(before.freezeFrameClipIDs(linkedToSilenceSource: silence.assetID) == [holdID])
		#expect(before.freezeFrameClipIDs(linkedToSilenceSource: standaloneSilence.id).isEmpty)

		undo.beginUndoGrouping()
		controller.deleteSourceAsset(standaloneSilence.id)
		undo.endUndoGrouping()
		#expect(controller.project.timelineClip(id: holdID) != nil)
		undo.undo()
		#expect(controller.project == before)

		undo.beginUndoGrouping()
		controller.deleteSourceAsset(silence.assetID)
		undo.endUndoGrouping()
		let after = controller.project
		#expect(after.timelineClip(id: holdID) == nil)
		#expect(after.timelineClip(id: silenceID) == nil)
		#expect(after.timelineClip(id: copy.id) == nil)
		#expect(after.asset(id: hold.id) != nil)
		#expect(after.asset(id: silence.assetID) == nil)
		#expect(after.asset(id: standaloneSilence.id) != nil)
		let clips = try #require(after.track(id: video.id)).sortedClips
		#expect(clips.map(\.timelineStart) == [.zero, time(magnetic ? 1 : 1.5)])
		for clip in clips {
			let audioID = try #require(clip.linkedClipID)
			#expect(after.timelineClip(id: audioID)?.timelineStart == clip.timelineStart)
		}
		undo.undo()
		#expect(controller.project == before)
		undo.redo()
		#expect(controller.project == after)
	}

	@Test func openingAnOlderBrokenProjectRemovesOnlyOrphanedSilence() throws {
		let source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		var project = TrimatoProject()
		project.media = [source]
		_ = try project.append(asset: source)
		let video = try #require(project.tracks.first { $0.kind == .video })
		let request = FreezeFrameRequest(trackID: video.id, clip: video.clips[0], time: time(1))
		let holdID = try project.insertFreezeFrame(still(seconds: 0.5), at: request)
		let silenceID = try #require(project.timelineClip(id: holdID)?.linkedClipID)
		var independent = try #require(project.timelineClip(id: silenceID))
		independent.id = UUID()
		independent.linkedClipID = nil
		project.tracks.append(TimelineTrack(name: "Music", kind: .audio, clips: [independent]))
		// The old primary-track delete left the linked Silence behind.
		try project.removeClip(id: holdID)
		try #require(project.timelineClip(id: silenceID) != nil)
		let recovered = try ProjectDocument.decodeProject(from: ProjectDocument.packageWrapper(for: project))
		#expect(recovered.timelineClip(id: silenceID) == nil)
		#expect(recovered.timelineClip(id: independent.id) == independent)
		#expect(recovered.track(id: video.id) == project.track(id: video.id))
	}

	@Test(.timeLimit(.minutes(1))) func exportsTheRequestedFreezeFrameWithSilence() async throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let movie = folder.appendingPathComponent("source.mov")
		let output = folder.appendingPathComponent("freeze.mp4")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-hide_banner", "-nostdin", "-y",
			"-f", "lavfi", "-i", "color=red:s=160x90:r=20:d=1",
			"-f", "lavfi", "-i", "color=lime:s=160x90:r=20:d=2",
			"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
			"-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]",
			"-map", "[v]", "-map", "2:a", "-c:v", "prores_ks", "-pix_fmt", "yuv422p10le",
			"-c:a", "aac", "-ac", "2", movie.path,
		])
		var source = asset(name: "Camera", seconds: 3, video: true, audio: true)
		source.originalPath = movie.path
		var project = TrimatoProject()
		project.format = ProjectFormat(mode: .custom, width: 160, height: 90, frameRate: 20)
		project.media = [source]
		let trimmed = SourceSegment(sourceRange: ProjectTimeRange(start: time(0.5), duration: time(2)))
		let sourceClipID = try project.append(asset: source, segments: [trimmed])
		try project.renameTrackClip(id: sourceClipID, to: "Coffee Pour")
		let track = try #require(project.tracks.first { $0.kind == .video })
		let controller = ProjectController(document: ProjectDocument(project: project))
		let setupPlayer = ProjectPlayerViewModel()
		controller.installProjectPlayer(setupPlayer)
		controller.activeTimelineTrackID = track.id
		setupPlayer.prepare(project: project, mediaURLs: [source.id: movie], initialTime: time(0.75))
		_ = try await waitForPlayback(setupPlayer)
		let cancelled = try #require(controller.requestFreezeFrame())
		let cancelledSession = FreezeFrameWindowSession(controller: controller, projectWindow: nil, request: cancelled)
		try await closeHiddenWindow(for: cancelledSession)
		#expect(controller.project == project)
		let request = try #require(controller.requestFreezeFrame())
		#expect(request.time == time(0.75))
		controller.freezeFrameWindowClosed(cancelled)
		#expect(controller.freezeFrameRequest?.id == request.id)
		let session = FreezeFrameWindowSession(controller: controller, projectWindow: nil, request: request)
		session.confirm(time(1.01))
		#expect(controller.project == project)
		try await closeHiddenWindow(for: session)
		controller.freezeFrameWindowClosed(request)
		for _ in 0..<500 where controller.project == project { try await Task.sleep(for: .milliseconds(10)) }
		#expect(controller.project.media.filter { $0.embeddedFreezeFramePNG != nil }.count == 1)
		let hold = try #require(controller.project.media.first { $0.embeddedFreezeFramePNG != nil })
		#expect(controller.project.recordingsFolderBookmark == nil)
		#expect(hold.originalPath.isEmpty)
		#expect(hold.projectRelativePath == nil)
		#expect(!hold.usesExternalMedia)
		let frame = try #require(hold.embeddedFreezeFramePNG)
		#expect(try greenComponent(of: frame) > 180)

		let package = try ProjectDocument.packageWrapper(for: controller.project)
		let framesFolder = try #require(package.fileWrappers?["Freeze Frames"])
		#expect(framesFolder.fileWrappers?["\(hold.id.uuidString).png"]?.regularFileContents == frame)
		let originalURL = folder.appendingPathComponent("Original.trimato")
		try package.write(to: originalURL, options: .atomic, originalContentsURL: nil)
		let movedFolder = folder.appendingPathComponent("Moved", isDirectory: true)
		try FileManager.default.createDirectory(at: movedFolder, withIntermediateDirectories: false)
		let movedURL = movedFolder.appendingPathComponent("Renamed.trimato")
		try FileManager.default.moveItem(at: originalURL, to: movedURL)
		project = try ProjectDocument.decodeProject(from: FileWrapper(url: movedURL))
		#expect(project == controller.project)
		let savedTrack = try #require(project.track(id: track.id))
		let savedHold = try #require(savedTrack.clips.first { $0.assetID == hold.id })
		#expect(savedHold.displayName == "Coffee Pour (Freeze Frame)")
		let reopened = ProjectController(document: ProjectDocument(project: project))
		let urls = reopened.resolvedMediaURLs()
		let resolvedHold = try #require(urls[hold.id])
		#expect(try Data(contentsOf: resolvedHold) == frame)
		let previewFrame = try await ProjectFrameExporter.png(project: project, mediaURLs: urls, at: time(1.5), captions: false)
		#expect(try greenComponent(of: previewFrame) > 180)
		let preview = try await ProjectCompositionBuilder.build(project: project, mediaURLs: urls)
		defer { for url in preview.temporaryMediaURLs { ProxyMediaManager.removeProxy(at: url) } }
		let audio = try #require(try await preview.composition.loadTracks(withMediaType: .audio).first)
		let segments = audio.segments.filter { !$0.isEmpty }
		try #require(segments.count == 2)
		#expect(ProjectTime(segments[0].timeMapping.target.end) == time(0.75))
		#expect(ProjectTime(segments[1].timeMapping.target.start) == time(1.76))

		try await ProjectExporter.export(project: project, mediaURLs: urls, format: .h264MP4, to: output,
			progress: { _ in })
		let report = try await FFmpegMediaProbe.inspect(url: output)
		#expect(abs(report.duration - 3.01) < 0.1)
		let frames = AVAssetImageGenerator(asset: AVURLAsset(url: output))
		let exportedFrame = try await frames.image(at: time(1.5).cmTime).image
		#expect(try greenComponent(of: exportedFrame) > 180)
		#expect(try await peakAudioSample(in: output, startingAt: "0.3") > 100)
		#expect(try await peakAudioSample(in: output, startingAt: "1.1") <= 8)
		#expect(try await peakAudioSample(in: output, startingAt: "1.9") > 100)

		let player = ProjectPlayerViewModel()
		reopened.installProjectPlayer(player)
		let undo = UndoManager()
		undo.groupsByEvent = false
		reopened.installUndoManager(undo)
		player.prepare(project: reopened.project, mediaURLs: urls, initialTime: time(1.5))
		let originalItem = try await waitForPlayback(player)
		let videoTrack = try #require(try await originalItem.asset.loadTracks(withMediaType: .video).first as? AVCompositionTrack)
		let stillFiles = videoTrack.segments.compactMap(\.sourceURL).filter { $0.pathComponents.contains("TrimatoRenderLeases") }
		try #require(!stillFiles.isEmpty)

		undo.beginUndoGrouping()
		reopened.deleteSourceAsset(hold.id)
		undo.endUndoGrouping()
		player.prepare(project: reopened.project, mediaURLs: reopened.resolvedMediaURLs(), initialTime: time(1.5))
		#expect(player.player.currentItem === originalItem)
		#expect(stillFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
		let updatedItem = try await waitForPlayback(player)
		#expect(updatedItem !== originalItem)
		#expect(stillFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
		let updatedAudio = try #require(try await updatedItem.asset.loadTracks(withMediaType: .audio).first as? AVCompositionTrack)
		let audibleSegments = updatedAudio.segments.filter { !$0.isEmpty }
		#expect(!updatedAudio.segments.contains { $0.isEmpty })
		#expect(ProjectTime(try await updatedAudio.load(.timeRange).duration) == time(2))
		#expect(ProjectTime(audibleSegments.last?.timeMapping.target.end ?? .invalid) == time(2))

		undo.undo()
		player.prepare(project: reopened.project, mediaURLs: reopened.resolvedMediaURLs(), initialTime: time(1.5))
		_ = try await waitForPlayback(player)
		#expect(player.duration == project.duration)
		undo.redo()
		player.prepare(project: reopened.project, mediaURLs: reopened.resolvedMediaURLs(), initialTime: time(1.5))
		_ = try await waitForPlayback(player)
		#expect(player.duration == time(2))
	}

	private func waitForPlayback(_ player: ProjectPlayerViewModel) async throws -> AVPlayerItem {
		for _ in 0..<1000 where player.isPreparing { try await Task.sleep(for: .milliseconds(10)) }
		try #require(!player.isPreparing)
		try #require(player.errorMessage == nil)
		try #require(player.canControlPlayback)
		return try #require(player.player.currentItem)
	}

	private func closeHiddenWindow(for session: FreezeFrameWindowSession) async throws {
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
			styleMask: [.titled, .closable], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.title = FreezeFrameWindowSession.title
		var didClose = false
		session.open(using: {}, dismiss: {}) { didClose = true }
		#expect(!window.isVisible)
		window.close()
		for _ in 0..<100 where !didClose { try await Task.sleep(for: .milliseconds(10)) }
		try #require(didClose)
	}

	private func peakAudioSample(in url: URL, startingAt seconds: String) async throws -> Int {
		let result = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v", "error", "-nostdin", "-ss", seconds, "-i", url.path,
			"-t", "0.2", "-vn", "-f", "s16le", "pipe:1",
		])
		let samples = result.standardOutput.withUnsafeBytes { bytes in
			bytes.bindMemory(to: Int16.self).map { abs(Int(Int16(littleEndian: $0))) }
		}
		return try #require(samples.max())
	}

	private func greenComponent(of png: Data) throws -> UInt8 {
		let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
		let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
		return try greenComponent(of: image)
	}

	private func greenComponent(of image: CGImage) throws -> UInt8 {
		let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
			space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
		return try #require(context.data).load(fromByteOffset: 1, as: UInt8.self)
	}

	private func asset(name: String, seconds: Double, video: Bool, audio: Bool) -> MediaAssetRecord {
		let duration = time(seconds)
		return MediaAssetRecord(name: name, originalPath: "", duration: duration, naturalWidth: video ? 160 : nil,
			naturalHeight: video ? 90 : nil, frameRate: video ? 20 : nil, hasAudio: audio,
			sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
			playbackMode: .nativePassthrough)
	}

	private func still(seconds: Double) -> MediaAssetRecord {
		var hold = asset(name: "Freeze Frame", seconds: seconds, video: true, audio: false)
		hold.image = ImageAppearance()
		hold.projectRelativePath = "Freeze Frames/hold.png"
		return hold
	}

	private func time(_ seconds: Double) -> ProjectTime {
		ProjectTime(seconds: seconds)
	}
}
