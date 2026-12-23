import AppKit
import AVFoundation
@testable import Trimato

@main struct AudioExportIntegrityCheck {
	@MainActor static func main() async {
		setbuf(stdout, nil)
		do { try await run() }
		catch { print("FAIL \(error)"); exit(1) }
	}

	@MainActor static func movieChecks(_ root: URL, _ sound: URL, _ ranges: [CMTimeRange]) async throws {
		let source = root.appendingPathComponent("video.mov")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-nostdin","-f","lavfi","-i",
			"color=c=blue:s=320x180:r=24:d=12","-i",sound.path,"-c:v","h264_videotoolbox","-allow_sw","1","-c:a","copy",source.path])
		let audio = AudioProcessingFormat(sampleRate: 48000, channels: 2)
		for native in [true, false] {
			let context = AudioExportContext(duration: 8, source: audio, ffmpeg: !native)
			for format in [ExportFormat.h264MP4, .compactMP4, .hevcMovie, .h264QuickTime, .hevcMP4, .proRes422LT] {
				for change in [false, true] {
					let url = root.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
					var value = context.displayed(.automatic, format: format)
					if change {
						value.channels = .mono
						value.sampleRate = 32000
						if format.usesAAC { value.kbps = 64 }
						value = context.custom(value, format: format)
					}
					let settings = context.selection(value, format: format)
					let target = context.defaults(for: format)
					let label = format.usesAAC ? target.title : "Uncompressed"
					print("Movie Apple \(native) \(format) \(change ? "custom" : label)")
					if native {
						try await ClipExporter.export(asset: AVURLAsset(url: source), sourceRanges: ranges, sourceContentType: nil,
							format: format, to: url, settings: settings, progress: { _ in })
					} else {
						try await FFmpegClipExporter.export(sourceURL: source, sourceRanges: ranges, hasAudio: true,
							format: format, to: url, settings: settings, progress: { _ in })
					}
					let report = try await FFmpegMediaProbe.inspect(url: url)
					let stream = report.audioStream!
					let bps = Int(stream.bitRate ?? "") ?? 0
					print("Audio \(stream.codecName ?? "?") \(bps) bps \(stream.sampleRate ?? "?") Hz \(stream.channels ?? 0) channels")
					precondition(report.videoStream != nil && abs(report.duration - 8) < 0.1)
					precondition(stream.channels == (change ? 1 : 2))
					if change || target.sampleRate != nil { precondition(stream.sampleRate == (change ? "32000" : "48000")) }
					if format.usesAAC {
						precondition(stream.codecName == "aac")
						if let expected = change ? 64000 : target.bitsPerSecond {
							precondition(abs(Double(bps) / Double(expected) - 1) < 0.18)
						}
					} else { precondition(stream.codecName == "pcm_s24le") }
				}
			}
		}
	}

	@MainActor static func run() async throws {
		precondition(NSApp == nil)
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let source = root.appendingPathComponent("source.wav")
		let mono = root.appendingPathComponent("mono.wav")
		func render(_ args: [String]) async throws {
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-nostdin"] + args)
		}
		try await render(["-f","lavfi","-i","anoisesrc=amplitude=0.15:duration=12:r=48000:seed=46",
			"-f","lavfi","-i","anoisesrc=amplitude=0.15:duration=12:r=48000:seed=73",
			"-filter_complex","[0:a][1:a]join=inputs=2:channel_layout=stereo,aeval=val(0)+0.3*sin(2*PI*440*t)|val(1)+0.3*sin(2*PI*880*t):c=stereo",source.path])
		try await render(["-i",source.path,"-ac","1",mono.path])
		let ranges = [1,7].map { CMTimeRange(start: CMTime(value: $0, timescale: 1), duration: CMTime(value: 4, timescale: 1)) }
		func check(_ url: URL, _ format: ExportFormat, _ settings: AudioExportSettings, duplicate: Bool = false, gain: Double = 1) async throws {
			let report = try await FFmpegMediaProbe.inspect(url: url)
			let stream = report.audioStream!
			let count = settings.channels == .mono ? 1 : 2
			let rate = settings.sampleRate == 0 ? 48000 : settings.sampleRate
			let bps = Double(stream.bitRate ?? "") ?? 0
			let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
			print("start \(stream.startTime ?? "-") duration \(report.duration) bps \(bps) bytes \(bytes)")
			precondition(abs(report.duration - 8) < 0.01 && stream.channels == count && stream.sampleRate == String(rate))
			if format.usesAAC {
				precondition(stream.codecName == "aac")
				precondition(abs(bps / Double(settings.kbps * 1000) - 1) < 0.18)
				precondition(abs(Double(bytes) / Double(settings.kbps * 1000) - 1) < 0.2)
			}
			let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",url.path,"-f","f32le","-"]).standardOutput
			let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
			precondition(abs(samples.count / count - rate * 8) < 3200)
			precondition(samples.allSatisfy { $0.isFinite && abs($0) < 1 })
			for start in [1, 5] {
				for ch in 0..<count {
					for frequency in [440, 880] {
						let angle = Double(frequency) * 2 * Double.pi / Double(rate)
						var x = 0.0, y = 0.0
						for i in 0..<rate {
							let sample = Double(samples[(start * rate + i) * count + ch])
							x += sample * sin(angle * Double(i))
							y += sample * cos(angle * Double(i))
						}
						let expected = (count == 1 || duplicate) ? 0.15 : (frequency == 440 * (ch + 1) ? 0.3 : 0)
						let measured = 2 * hypot(x, y) / Double(rate)
						precondition(abs(measured - expected * gain) < 0.04, "\(measured) vs \(expected)")
					}
				}
			}
		}
		func test(_ format: ExportFormat, _ choice: AudioExportSettings, duplicate: Bool = false) async throws {
			for native in [true, false] {
				let url = root.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
				let input = duplicate ? mono : source
				print("Apple \(native) \(format) \(choice)")
				if native {
					try await ClipExporter.export(asset: AVURLAsset(url: input), sourceRanges: ranges, sourceContentType: nil,
						format: format, to: url, settings: choice, progress: { _ in })
				} else {
					try await FFmpegClipExporter.export(sourceURL: input, sourceRanges: ranges, hasAudio: true,
						format: format, to: url, settings: choice, progress: { _ in })
				}
				try await check(url, format, choice, duplicate: duplicate)
			}
		}
		try await test(.m4aAppleLossless, .init(channels: .mono, sampleRate: 22050))
		for quality in AudioExportSettings.Quality.allCases where quality.preset != nil {
			try await test(.m4a, .preset(quality, sourceRate: 48000))
		}
		for hz in AudioExportCapabilities.rates {
			try await test(.m4a, .init(quality: .custom, channels: .mono, sampleRate: hz, kbps: 64))
		}
		for format in [ExportFormat.wav, .wav24, .flac, .m4aAppleLossless] {
			try await test(format, .init(channels: .mono, sampleRate: 44100))
			try await test(format, .init(channels: .stereo, sampleRate: 32000), duplicate: true)
		}
		precondition(NSApp == nil)
		for native in [true, false] {
			let url = root.appendingPathComponent("default-\(native).m4a")
			if native {
				try await ClipExporter.export(asset: AVURLAsset(url: source), sourceRanges: ranges, sourceContentType: nil,
					format: .m4a, to: url, progress: { _ in })
			} else {
				try await FFmpegClipExporter.export(sourceURL: source, sourceRanges: ranges, hasAudio: true,
					format: .m4a, to: url, progress: { _ in })
			}
			let stream = try await FFmpegMediaProbe.inspect(url: url).audioStream!
			let bitrate = Int(stream.bitRate ?? "") ?? 0
			precondition(stream.channels == 2 && stream.sampleRate == "48000" && stream.codecName == "aac")
			precondition((270000...345000).contains(bitrate))
			print("Default Apple \(native) stereo bps \(bitrate)")
		}
		try await movieChecks(root, source, ranges)
		let mixed = root.appendingPathComponent("mixed.m4a")
		let podcast = AudioExportSettings.preset(.podcast, sourceRate: 48000)
		try await StandaloneClipMix(masterVolumeDB: -6).exportAudio(asset: AVURLAsset(url: source),
			range: CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 8, timescale: 1)),
			format: .m4a, to: mixed, settings: podcast, progress: { _ in })
		try await check(mixed, .m4a, podcast, gain: pow(10, -6.0 / 20))
		do {
			try await ExportOutputValidator.validate(mixed, duration: 8, video: false, audio: true,
				configuration: .init(sampleRate: 44100, channels: 2), format: .m4a)
			preconditionFailure("Accepted wrong configuration")
		} catch ExportFailure.audioConfiguration {}
		// A single continuous range containing full-scale correlated sound,
		// one side only, and equal opposite sides exercises the mixing matrix.
		let loud = root.appendingPathComponent("loud.wav")
		try await render(["-f","lavfi","-i",
			"aevalsrc=0.99*sin(2*PI*440*t)|0.99*sin(2*PI*440*t)*(lt(t\\,1)-gte(t\\,2)):s=48000:d=3",loud.path])
		for native in [true, false] {
			let url = root.appendingPathComponent("peak-\(native).wav")
			let range = CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1))
			let choice = AudioExportSettings(channels: .mono)
			if native {
				try await ClipExporter.export(asset: AVURLAsset(url: loud), sourceRanges: [range], sourceContentType: nil,
					format: .wav, to: url, settings: choice, progress: { _ in })
			} else {
				try await FFmpegClipExporter.export(sourceURL: loud, sourceRanges: [range], hasAudio: true,
					format: .wav, to: url, settings: choice, progress: { _ in })
			}
			let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",url.path,"-f","f32le","-"]).standardOutput
			let values = data.withUnsafeBytes { $0.bindMemory(to: Float.self).map { abs($0) } }
			precondition(values.count == 144000)
			for (i, peak) in [Float(0.99), 0.495, 0].enumerated() {
				let start = i * 48000
				precondition(abs(values[start..<(start + 48000)].max()! - peak) < 0.0001)
			}
		}
		print("PASS audio integrity")
	}
}
