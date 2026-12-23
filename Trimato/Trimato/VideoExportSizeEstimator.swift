import AVFoundation
import SwiftUI

nonisolated enum VideoExportSizeEstimator {
	static func bytes(_ context: VideoExportContext, format: ExportFormat, video: VideoExportSettings,
		audio: AudioExportSettings, sound: AudioExportContext?, spatial: Bool, nativeEstimate: Int64? = nil) -> Int64? {
		guard context.duration.isFinite, context.duration > 0 else { return nil }
		let setting = video.applicable(to: format)
		let size = setting.size(context.size)
		let rate = setting.fps > 0 ? setting.fps : context.rate
		let pixels = size.width * size.height
		let picture: Double
		if format == .original {
			guard let original = context.sourceBitRate, original > 0 else { return nil }
			picture = original
		} else if format.isProRes {
			let base: Double = switch format {
			case .proRes422LT: 102
			case .proRes422HQ: 220
			case .proRes4444: 330
			default: 147
			}
			picture = base * 1_000_000 * pixels / (1920 * 1080) * rate / 29.97
		} else if context.usesPreset(format, video: setting, audio: audio) {
			if let nativeEstimate, nativeEstimate > 0, !spatial { return nativeEstimate }
			picture = Double(setting.target(format, size: size, rate: rate) ?? 0)
		} else {
			picture = Double(setting.target(format, size: size, rate: rate) ?? 0)
		}
		let audioBytes: Int64
		if let sound {
			if spatial || format == .original {
				audioBytes = Int64(context.duration * (context.spatialBitRate ?? 320000) / 8)
			} else {
				audioBytes = AudioExportSizeEstimator.bytes(sound, audio, format) ?? Int64(context.duration * 32000)
			}
		} else { audioBytes = 0 }
		return Int64(exactly: ((picture * context.duration / 8 + Double(audioBytes)) * 1.005).rounded())
	}
}

struct ExportSizeView: View {
	let context: VideoExportContext?
	let format: ExportFormat
	let video: VideoExportSettings
	let audio: AudioExportSettings
	let sound: AudioExportContext?
	var spatial = false
	@State private var estimate: (ExportFormat, Int64)?

	private var preset: ExportFormat? {
		guard let context, !format.isAudioOnly, !spatial, format.exportPreset != nil,
			context.usesPreset(format, video: video, audio: audio) else { return nil }
		return format
	}

	private var bytes: Int64? {
		if format.isAudioOnly, let sound { return AudioExportSizeEstimator.bytes(sound, audio, format) }
		guard let context else { return nil }
		return VideoExportSizeEstimator.bytes(context, format: format, video: video,
			audio: audio, sound: sound, spatial: spatial,
			nativeEstimate: estimate?.0 == preset ? estimate?.1 : nil)
	}

	var body: some View {
		Group {
			if let bytes {
				let label = format == .flac || format == .m4aAppleLossless ? "Size before compression" : "Estimated file size"
				let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
				Text("\(label), \(size)")
			}
		}
		.task(id: preset) {
			guard let context, let asset = context.estimateAsset, let preset, let name = preset.exportPreset,
				let session = AVAssetExportSession(asset: asset, presetName: name) else { return }
			session.outputFileType = preset.fileType
			session.timeRange = CMTimeRange(start: context.start, duration: CMTime(seconds: context.duration, preferredTimescale: 600000))
			if let value = try? await session.estimatedOutputFileLengthInBytes, value > 0, !Task.isCancelled {
				estimate = (preset, value)
			}
		}
	}
}
