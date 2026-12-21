import AppKit
import AVFoundation
@testable import Trimato

// File-only investigation. Supply the folder containing Clips and the exported movie.
// Repetition is diagnostic only. Loops, silence and test tones are legitimate audio.
@main struct AudioContinuityCheck {
	enum Failure: Error { case unexpected(String) }

	@MainActor static func main() async {
		precondition(NSApp == nil)
		setbuf(stdout, nil)
		do {
			guard CommandLine.arguments.count > 2 else { throw Failure.unexpected("Missing project folder") }
			let folder = URL(fileURLWithPath: CommandLine.arguments[2])
			let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
			defer { try? FileManager.default.removeItem(at: root) }
			let camera = folder.appendingPathComponent("Clips/C0017.MP4")
			let copy = root.appendingPathComponent("second.MP4")
			try FileManager.default.copyItem(at: camera, to: copy)
			let converted = root.appendingPathComponent("float.mov")
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
				"-v","error","-nostdin","-i",camera.path,"-map","0:a:0","-c:a","pcm_f32le",converted.path])
			let a = AVURLAsset(url: converted)
			let b = AVURLAsset(url: camera)
			let composition = AVMutableComposition()
			guard let first = try await a.loadTracks(withMediaType: .audio).first,
				let second = try await b.loadTracks(withMediaType: .audio).first,
				let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
				else { throw Failure.unexpected("Missing audio track") }
			try track.insertTimeRange(try await first.load(.timeRange), of: first, at: .zero)
			print("AVFoundation accepts camera on float track: \(composition.mutableTrack(compatibleWith: second) != nil)")
			let file = folder.appendingPathComponent("chicken test.trimato/project.json")
			let saved = try JSONDecoder().decode(TrimatoProject.self, from: Data(contentsOf: file))
			guard let effect = saved.tracks.first(where: { $0.role == .primaryAudio })?.clips.first else {
				throw Failure.unexpected("Missing first clip")
			}
			let normalized = CommandLine.arguments.contains("--uniform")
			var failures = [String]()
			// 0 original, 1 gain only, 2 gain and all three saved effects.
			for modes in [[0,0],[1,1],[0,1],[1,0],[2,0],[0,2],[2,1],[1,2],[2,2]] {
				do {
					let urls = [camera,copy].enumerated().map { index, url in
						normalized && modes[index] == 0 ? converted : url
					}
					try await check(modes, urls, effect, root)
				} catch {
					print("Mismatch \(modes) \(error)")
					failures.append(String(describing: modes))
				}
			}
			let movie = folder.appendingPathComponent("chicken.mp4")
			if FileManager.default.fileExists(atPath: movie.path) { try await inspect(movie) }
			guard failures.isEmpty else { throw Failure.unexpected(failures.joined()) }
			precondition(NSApp == nil)
		} catch { print("FAIL \(error)"); exit(1) }
	}

	// Compare decoded PCM against separate single-clip renders, including a
	// distinct gain-only case that forces conversion without changing content much.
	@MainActor static func check(_ modes: [Int], _ sources: [URL], _ effect: TimelineClip, _ root: URL) async throws {
		let part = SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(seconds: 1.5015)))
		var project = TrimatoProject(name: "Camera check")
		project.format = ProjectFormat(mode: .custom, width: 3840, height: 2160, frameRate: 30000.0 / 1001)
		var urls = [UUID: URL]()
		var audio = [TimelineClip]()
		for (i, url) in sources.enumerated() {
			let record = MediaAssetRecord(name: "Camera", originalPath: url.path, duration: part.duration,
				naturalWidth: nil, naturalHeight: nil, frameRate: nil, hasAudio: true,
				sourceEdit: [part], playbackMode: .nativePassthrough)
			project.media.append(record)
			urls[record.id] = url
			var clip = TimelineClip(assetID: record.id, name: "Sound", segments: [part],
				timelineStart: i == 0 ? .zero : part.duration)
			if modes[i] != 0 { clip.audioSettings = effect.audioSettings }
			if modes[i] == 2 { clip.filters = effect.filters }
			audio.append(clip)
		}
		project.tracks = [TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: audio)]
		func render(_ input: TrimatoProject) async throws -> Data {
			let url = root.appendingPathComponent(UUID().uuidString + ".wav")
			defer { try? FileManager.default.removeItem(at: url) }
			try await ProjectExporter.export(project: input, mediaURLs: urls, format: .wav24, to: url,
				audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			return try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
				"-v","error","-nostdin","-i",url.path,"-f","s16le","-"]).standardOutput
		}
		var reference = Data()
		for var clip in audio {
			clip.timelineStart = .zero
			var single = project
			single.tracks[0].clips = [clip]
			reference.append(try await render(single))
		}
		let combined = try await render(project)
		guard combined.count == 144144 * 4, reference.count == combined.count else {
			throw Failure.unexpected("bytes \(combined.count) reference \(reference.count)")
		}
		let worst = combined.withUnsafeBytes { left in reference.withUnsafeBytes { right in
			zip(left.bindMemory(to: Int16.self), right.bindMemory(to: Int16.self)).reduce(0) {
				max($0, abs(Int($1.0) - Int($1.1)))
			}
		} }
		guard worst <= 2 else { throw Failure.unexpected("PCM difference \(worst)") }
		print("PASS \(modes) frames \(combined.count / 4) maximum PCM difference \(worst)")
	}

	static func inspect(_ url: URL) async throws {
		// Compare consecutive blocks of 16,384 decoded stereo frames.
		let file = try AVAudioFile(forReading: url)
		let format = file.processingFormat
		guard format.sampleRate == 48000, format.channelCount == 2,
			let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else { throw Failure.unexpected("format") }
		var previous = Data()
		var run = 0, longest = 0, end = 0
		while true {
			try file.read(into: buffer)
			guard buffer.frameLength == buffer.frameCapacity else { break }
			var block = Data()
			for channel in 0..<2 {
				block.append(Data(bytes: buffer.floatChannelData![channel], count: Int(buffer.frameLength) * 4))
			}
			run = previous == block ? run + 1 : 0
			if run > longest { longest = run; end = Int(file.framePosition) }
			previous = block
		}
		print("Diagnostic: repeated 16384-frame blocks \(longest), end \(Double(end) / format.sampleRate) s")
	}
}
