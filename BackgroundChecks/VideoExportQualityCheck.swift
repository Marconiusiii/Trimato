import AppKit
import AVFoundation
@testable import Trimato

@main struct VideoExportQualityCheck {
	@MainActor static func main() async {
		setbuf(stdout, nil)
		precondition(NSApp == nil)
		do {
			let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: root) }
			try await run(root)
			precondition(NSApp == nil)
		} catch { print("FAIL", error); exit(1) }
	}

	@MainActor static func run(_ root: URL) async throws {
		let input = root.appendingPathComponent("portrait.mov")
		let sound = true
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"testsrc2=size=180x320:rate=30:duration=1","-f","lavfi","-i","sine=frequency=550:sample_rate=48000:duration=1",
			"-c:v","prores_ks","-profile:v","2","-c:a","pcm_s16le",input.path])
		let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
		let segment = SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(seconds: 1)))
		let record = MediaAssetRecord(name: "Fixture", originalPath: input.path, duration: ProjectTime(seconds: 1),
			naturalWidth: 180, naturalHeight: 320, frameRate: 30, hasAudio: sound, sourceEdit: [segment], playbackMode: .nativePassthrough)
		var project = TrimatoProject(name: "Video")
		project.format = ProjectFormat(mode: .custom, width: 180, height: 320, frameRate: 30)
		project.media = [record]
		func clip() -> TimelineClip { TimelineClip(assetID: record.id, name: "Fixture", segments: [segment], timelineStart: .zero) }
		project.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: [clip()])]
		if sound { project.tracks.append(TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: [clip()])) }
		func export(_ path: String, _ format: ExportFormat, _ settings: VideoExportSettings) async throws -> URL {
			let url = root.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
			switch path {
			case "project", "web":
				try await ProjectExporter.export(project: project, mediaURLs: [record.id: input], format: format,
					to: url, audioMode: .highQualityStereo, video: settings, progress: { _ in }, webOptimized: path == "web")
			case "clip":
				try await ClipExporter.export(asset: AVURLAsset(url: input), sourceRanges: [range], sourceContentType: nil,
					format: format, to: url, video: settings, progress: { _ in })
			default:
				try await FFmpegClipExporter.export(sourceURL: input, sourceRanges: [range], hasAudio: sound, format: format,
					to: url, video: settings, progress: { _ in })
			}
			return url
		}
		for path in CommandLine.arguments.contains("--layout") ? [] : ["project","clip","ffmpeg","web"] {
			for fps in [24.0, 120, 240, 120000.0/1001] {
				let video = VideoExportSettings(quality: .high, resolution: 480, fps: fps)
				print(path, fps)
				let url = try await export(path, .h264MP4, video)
				let report = try await FFmpegMediaProbe.inspect(url: url)
				print(report.videoStream?.displaySize as Any, report.frameRate as Any, report.duration, report.audioStream?.endSeconds as Any)
				precondition(report.videoStream?.displaySize == CGSize(width: 480, height: 854))
				precondition(abs((report.frameRate ?? 0) - fps) < 0.6 && abs(report.duration - 1) < 0.05)
				precondition(abs((report.audioStream?.endSeconds ?? 0) - 1) < 0.05)
			}
		}
		for (w,h,twist) in [(320,180,true),(320,180,false),(180,180,false),(192,240,false)] {
			let horizontal = root.appendingPathComponent(UUID().uuidString + ".mov")
			let oriented = root.appendingPathComponent(UUID().uuidString + ".mov")
			// Alternating frames catch duplicated or dropped pictures even if metadata says 120 fps.
			let raw = root.appendingPathComponent("frames.gray")
			var sourceFrames = Data()
			for index in 0..<30 {
				sourceFrames.append(Data(repeating: index.isMultiple(of: 2) ? 255 : 0, count: w * h))
			}
			try sourceFrames.write(to: raw)
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","rawvideo","-pix_fmt","gray",
				"-s","\(w)x\(h)","-framerate","120","-i",raw.path,"-c:v","prores_ks","-profile:v","2",horizontal.path])
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-display_rotation",twist ? "90" : "0",
				"-i",horizontal.path,"-c","copy",oriented.path])
			let context = await VideoExportContext.inspect(AVURLAsset(url: oriented), url: oriented, duration: 0.25, ffmpeg: false)!
			let selection = VideoExportSettings(quality: .high, resolution: 1080, fps: 120)
			let expected = CGSize(width: twist ? 1080 : (w == 320 ? 1920 : 1080), height: twist ? 1920 : (h == 240 ? 1350 : 1080))
			print("Export 1080",context.size,expected)
			precondition(selection.size(context.size) == expected)
			for route in ["project","clip","ffmpeg"] {
				let output = root.appendingPathComponent(UUID().uuidString + ".mp4")
				let ranges = [CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 4))]
				if route == "project" {
					let duration = ProjectTime(seconds: 0.25)
					let source = SourceSegment(sourceRange: .init(start: .zero, duration: duration))
					let media = MediaAssetRecord(name: "Orientation", originalPath: oriented.path, duration: duration,
						naturalWidth: Int(context.size.width), naturalHeight: Int(context.size.height), frameRate: 120,
						hasAudio: false, sourceEdit: [source], playbackMode: .nativePassthrough)
					var movie = TrimatoProject(name: "Orientation")
					movie.format = ProjectFormat(mode: .custom, width: Int(context.size.width), height: Int(context.size.height), frameRate: 120)
					movie.media = [media]
					let shot = TimelineClip(assetID: media.id, name: "Orientation", segments: [source], timelineStart: .zero)
					movie.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: [shot])]
					try await ProjectExporter.export(project: movie, mediaURLs: [media.id: oriented], format: .h264MP4,
						to: output, audioMode: .highQualityStereo, video: selection, progress: { _ in })
				} else if route == "clip" {
					try await ClipExporter.export(asset: AVURLAsset(url: oriented), sourceRanges: ranges,
						sourceContentType: nil, format: .h264MP4, to: output, video: selection, progress: { _ in })
				} else {
					try await FFmpegClipExporter.export(sourceURL: oriented, sourceRanges: ranges, hasAudio: false,
						format: .h264MP4, to: output, video: selection, progress: { _ in })
				}
				let report = try await FFmpegMediaProbe.inspect(url: output)
				print("Encoded", route, report.videoStream?.displaySize as Any,report.frameRate as Any, report.duration)
				precondition(report.videoStream?.displaySize == expected && abs((report.frameRate ?? 0)-120) < 0.1)
				let pixels = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",output.path,
					"-fps_mode","passthrough","-vf","scale=64:64","-pix_fmt","gray","-f","rawvideo","-"]).standardOutput
				precondition(pixels.count == 30 * 4096)
				for frame in 0..<30 {
					let slice = pixels[(frame * 4096)..<((frame + 1) * 4096)]
					precondition(frame.isMultiple(of: 2) ? slice.min()! > 215 : slice.max()! < 40)
				}
			}
		}
		print("PASS portrait and high rates")
	}

}
