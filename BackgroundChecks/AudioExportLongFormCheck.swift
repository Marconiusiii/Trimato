import AppKit
import AVFoundation
@testable import Trimato

@main struct AudioExportLongFormCheck {
	@MainActor static func main() async throws {
		setbuf(stdout, nil)
		precondition(NSApp == nil)
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let source = root.appendingPathComponent("input.wav")
		let seconds = 5340.0
		let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 48000))
		let settings = AudioExportSettings.preset(.standardSpeech, sourceRate: 48000)
		print(AudioExportCapabilities.bitrates(48000, 1))
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"anoisesrc=amplitude=0.2:duration=5340:r=48000:seed=17","-af","lowpass=f=5000","-ac","2",source.path])
		for apple in [true, false] {
			let url = root.appendingPathComponent("\(apple).m4a")
			if apple {
				try await AudioOnlyExporter.export(asset: AVURLAsset(url: source), audioMix: nil,
					timeRange: nil, format: .m4a, to: url, settings: settings, progress: { _ in })
			} else {
				try await FFmpegClipExporter.export(sourceURL: source, sourceRanges: [range], hasAudio: true,
					format: .m4a, to: url, settings: settings, progress: { _ in })
			}
			let report = try await FFmpegMediaProbe.inspect(url: url)
			let audio = report.audioStream!
			let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
			let bps = Double(audio.bitRate ?? "") ?? 0
			print("Apple \(apple) seconds \(report.duration) stream end \(audio.endSeconds ?? 0) bytes \(bytes) bps \(bps)")
			precondition(audio.channels == 1 && audio.sampleRate == "48000" && audio.codecName == "aac")
			precondition(abs(report.duration - seconds) < 0.01 && abs((audio.endSeconds ?? 0) - seconds) < 0.01 && abs(bps / 64000 - 1) < 0.1)
			precondition(abs(Double(bytes) / (seconds * 8000) - 1) < 0.1)
			for offset in [1, 2670, 5338] {
				let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-ss",String(offset),
					"-i",url.path,"-t","1","-f","f32le","-"]).standardOutput
				let values = data.withUnsafeBytes { $0.bindMemory(to: Float.self).map { abs($0) } }
				precondition(values.count == 48000 && values.allSatisfy { $0.isFinite && $0 < 1 })
				precondition(values.reduce(0, +) / 48000 > 0.01)
			}
		}
		precondition(NSApp == nil)
	}
}
