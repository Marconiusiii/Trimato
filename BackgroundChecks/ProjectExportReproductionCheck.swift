import AppKit
import AVFoundation
@testable import Trimato

// Supply the folder containing the project and Clips. No bookmark resolution,
// document windows or writes to the input folder. Use --camera for the short
// C0017 control, --pair for the first join, or --full for the entire edit.
@main struct ProjectExportReproductionCheck {
	enum Failure: Error { case invalid(String) }

	@MainActor static func main() async {
		precondition(NSApp == nil)
		setbuf(stdout, nil)
		do {
			try await run()
			precondition(NSApp == nil)
		} catch { print("FAIL \(error)"); exit(1) }
	}

	@MainActor static func run() async throws {
		let args = CommandLine.arguments
		guard args.count >= 3 else { throw Failure.invalid("Missing project folder") }
		let folder = URL(fileURLWithPath: args[2])
		let package = folder.appendingPathComponent("chicken test.trimato")
		var project = try ProjectDocument.decodeProject(from: FileWrapper(url: package, options: .immediate))
		guard let picture = project.tracks.firstIndex(where: { $0.role == .primaryVideo }),
			let audio = project.tracks.firstIndex(where: { $0.role == .primaryAudio }),
			project.tracks.count == 2, project.transitions.isEmpty,
			project.tracks[audio].clips.count == 5, project.tracks[picture].clips.count == 5,
			project.tracks[audio].clips.flatMap(\.segments).count == 11,
			abs(project.duration.seconds - 806.09007) < 0.00001 else { throw Failure.invalid("Unexpected edit") }
		for (v,a) in zip(project.tracks[picture].clips, project.tracks[audio].clips) {
			guard v.assetID == a.assetID, v.timelineStart == a.timelineStart,
				v.segments.map(\.sourceRange) == a.segments.map(\.sourceRange) else { throw Failure.invalid("Different audio and picture cuts") }
			print("Clip at \(a.timelineStart.seconds), segments \(a.segments.count), gain \(a.audioSettings.gainDecibels), effects \(a.filters.filter(\.enabled).map(\.kind))")
		}
		let camera = args.contains("--camera")
		let pair = args.contains("--pair")
		if pair || camera {
			for i in [audio, picture] {
				project.tracks[i].clips = Array(project.tracks[i].clips.prefix(2))
			}
		}
		if camera {
			guard let source = project.media.first(where: { $0.name == "C0017" }) else { throw Failure.invalid("Camera fixture") }
			for i in [audio, picture] {
				for j in 0...1 {
					project.tracks[i].clips[j].assetID = source.id
					if args.contains("--cuts") {
						let order = j == 0 ? [2, 0, 3] : [1, 3, 0, 4, 2]
						project.tracks[i].clips[j].segments = order.map { index in
							SourceSegment(sourceRange: .init(start: ProjectTime(seconds: Double(index) * 0.3003),
								duration: ProjectTime(seconds: 0.3003)))
						}
					} else {
						project.tracks[i].clips[j].segments = source.sourceEdit
					}
					let start = j == 0 ? ProjectTime.zero : project.tracks[i].clips[0].timelineEnd
					project.tracks[i].clips[j].timelineStart = start
				}
			}
		}
		project.primaryTimeline = project.tracks[picture].clips
		let used = Set(project.tracks.flatMap(\.clips).map(\.assetID))
		project.media.removeAll { !used.contains($0.id) }
		var urls = [UUID: URL]()
		for record in project.media {
			let name = URL(fileURLWithPath: record.originalPath).lastPathComponent
			let file = folder.appendingPathComponent("Clips").appendingPathComponent(name)
			guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
				Int64(size) == record.sourceFingerprint?.fileSize else {
				print("Missing or incomplete \(name)")
				continue
			}
			urls[record.id] = file
		}
		guard camera || pair || args.contains("--full") else { print("Manifest checked, \(urls.count) of \(used.count) files available"); return }
		guard urls.count == used.count else { throw Failure.invalid("Waiting for source files") }
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: root) }
		// Render each clip separately so a repeated or truncated mixed track
		// cannot become its own reference. Sample inside every source segment.
		var checks = [(Double, [Float])]()
		for var clip in project.tracks[audio].clips {
			let start = clip.timelineStart.seconds
			clip.timelineStart = .zero
			clip.linkedClipID = nil
			var single = project
			single.tracks = [TimelineTrack(name: "Reference", kind: .audio, role: .primaryAudio, clips: [clip])]
			single.primaryTimeline = []
			let reference = root.appendingPathComponent(UUID().uuidString + ".wav")
			defer { try? FileManager.default.removeItem(at: reference) }
			try await ProjectExporter.export(project: single, mediaURLs: urls, format: .wav24, to: reference,
				audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			var cursor = 0.0
			for part in clip.segments {
				for position in (part.duration.seconds < 0.5 ? [0.5] : [0.2, 0.8]) {
					let offset = cursor + position * part.duration.seconds - 0.1
					checks.append((start + offset, try await samples(reference, offset)))
				}
				cursor += part.duration.seconds
			}
		}
		for format in [ExportFormat.h264MP4, .compactMP4] {
			let file = root.appendingPathComponent("\(format).mp4")
			defer { try? FileManager.default.removeItem(at: file) }
			try await ProjectExporter.export(project: project, mediaURLs: urls, format: format, to: file,
				audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: true, nativeStallLimit: .seconds(30))
			let metadata = try await ExportOutputValidator.inspect(file)
			guard abs((metadata.audioStream?.endSeconds ?? 0) - project.duration.seconds) < 0.05,
				abs((metadata.videoStream?.endSeconds ?? 0) - project.duration.seconds) < 0.05 else { throw Failure.invalid("Duration") }
			for (time, expected) in checks {
				let actual = try await samples(file, time)
				guard expected.count == 19200, actual.count == expected.count else { throw Failure.invalid("Sample count at \(time)") }
				let error = zip(expected,actual).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) }
				let energy = expected.reduce(0.0) { $0 + Double($1 * $1) }
				// Allow AAC loss and a low noise floor during very quiet passages.
				guard error < max(0.0002, energy * 0.25) else {
					throw Failure.invalid("Decoded sound at \(time) s, relative error \(error / energy)")
				}
			}
			print("PASS \(format) \(project.duration.seconds) seconds, \(checks.count) decoded stereo comparisons")
		}
	}

	static func samples(_ url: URL, _ start: Double) async throws -> [Float] {
		let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-nostdin","-ss",String(start),"-i",url.path,"-map","0:a:0","-t","0.2",
			"-ar","48000","-ac","2","-f","f32le","-"]).standardOutput
		return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
	}
}
