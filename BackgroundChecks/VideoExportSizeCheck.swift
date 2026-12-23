import AppKit
import AVFoundation
@testable import Trimato

@main struct VideoExportSizeCheck {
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
		let input = root.appendingPathComponent("detail.mov")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"testsrc2=size=1280x720:rate=30:duration=3","-f","lavfi","-i","anoisesrc=amplitude=0.1:r=48000:duration=3:seed=56",
			"-ac","2","-c:v","prores_ks","-profile:v","2","-c:a","pcm_s16le",input.path])
		let range = CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1))
		let context = VideoExportContext(size: .init(width: 1280, height: 720), rate: 30, duration: 3)
		let sound = AudioExportContext(duration: 3, source: .init(sampleRate: 48000, channels: 2))
		let audio = AudioExportSettings.preset(.standardSpeech, sourceRate: 48000)
		for format in [ExportFormat.h264MP4, .hevcMP4, .proRes422LT, .proRes422, .proRes422HQ, .proRes4444] {
			var smallest = 0
			var scores: [Double] = []
			for quality in VideoExportSettings.Quality.allCases {
				if format.isProRes && quality != .automatic { continue }
				let video = VideoExportSettings(quality: quality, bitRate: quality == .custom ? 4_000_000 : 0)
				let choice = format.isProRes ? AudioExportSettings.automatic : audio
				let estimate = VideoExportSizeEstimator.bytes(context, format: format, video: video,
					audio: choice, sound: sound, spatial: false)!
				let url = root.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
				try await ClipExporter.export(asset: AVURLAsset(url: input), sourceRanges: [range],
					sourceContentType: nil, format: format, to: url, settings: choice, video: video, progress: { _ in })
				let report = try await FFmpegMediaProbe.inspect(url: url)
				let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
				print(format, quality, "estimate", estimate, "actual", bytes, "bps", report.videoStream?.bitRate ?? "-")
				precondition(abs(report.duration - 3) < 0.06 && report.videoStream?.width == 1280)
				precondition(estimate > 0 && bytes > 0)
				if !format.isProRes {
					precondition(report.audioStream?.channels == 1)
					if quality == .balanced { precondition(abs(Double(bytes) / Double(estimate) - 1) < 0.2) }
					if quality == .smallest { smallest = bytes }
					if quality == .maximum { precondition(bytes > smallest) }
					if [.smallest,.balanced,.maximum].contains(quality) {
						let comparison = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-i",input.path,"-i",url.path,
							"-lavfi","[0:v]format=yuv420p[ref];[1:v]format=yuv420p[out];[ref][out]ssim","-an","-f","null","-"])
						let score = comparison.standardError.components(separatedBy: "All:").last!.split(separator: " ").first!
						scores.append(Double(score)!)
						print("SSIM",score)
					}
				}
			}
			if !scores.isEmpty { precondition(scores.last! > scores.first!) }
		}
		print("PASS size and quality")
	}

}
