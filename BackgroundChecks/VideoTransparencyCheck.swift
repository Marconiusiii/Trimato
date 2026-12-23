import AppKit
import AVFoundation
@testable import Trimato

@main struct VideoTransparencyCheck {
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
		let input = root.appendingPathComponent("alpha.mov")
		let sound = false
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"color=red@0:s=180x320:r=30:d=1,format=rgba,drawbox=x=60:y=0:w=60:h=320:color=red@0.5:t=fill:replace=1,drawbox=x=120:y=0:w=60:h=320:color=red:t=fill:replace=1",
			"-c:v","prores_ks","-profile:v","4","-pix_fmt","yuva444p10le",input.path])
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
		for path in ["clip","project","ffmpeg"] {
			for alpha in [true,false] {
				print(path, alpha)
				let url = try await export(path, .proRes4444, .init(transparency: alpha))
				let report = try await FFmpegMediaProbe.inspect(url: url)
				precondition(report.videoStream?.codecTag == "ap4h")
				let pixels = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",url.path,
					"-frames:v","1","-pix_fmt","rgba","-f","rawvideo","-"]).standardOutput
				let values = [30,90,150].map { x in Array(pixels[(x*4)..<(x*4+4)]) }
				print(values)
				precondition(values[2][0] > 200 && values[2][3] > 250)
				if alpha {
					precondition(values[0][3] < 5 && abs(Int(values[1][3])-128) < 6)
				} else {
					precondition(values.allSatisfy { $0[3] > 250 } && values[0][0] < 10)
				}
			}
		}
		print("PASS alpha")
	}

}
