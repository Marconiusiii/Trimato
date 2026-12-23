import AVFoundation

nonisolated extension ExportFormat {
	var isHEVC: Bool { self == .hevcMP4 || self == .hevcMovie }
	var isProRes: Bool { [.proRes422LT, .proRes422, .proRes422HQ, .proRes4444].contains(self) }
}

nonisolated struct VideoExportSettings: Equatable, Sendable {
	enum Quality: String, CaseIterable, Sendable {
		case automatic = "Default"
		case smallest = "Smallest file"
		case smaller = "Smaller file"
		case balanced = "Balanced"
		case high = "High"
		case veryHigh = "Very high"
		case maximum = "Maximum"
		case custom = "Custom"
	}

	var quality = Quality.automatic
	var resolution = 0
	var fps = 0.0
	var bitRate = 0
	var preserveHDR: Bool?
	var transparency = true
	static let automatic = Self()

	func applicable(to format: ExportFormat) -> Self {
		guard !format.isAudioOnly, format != .original else { return .automatic }
		var copy = self
		if format.isProRes { copy.quality = .automatic; copy.bitRate = 0 }
		if !format.supportsHDR { copy.preserveHDR = nil }
		if format != .proRes4444 { copy.transparency = true }
		return copy
	}

	func size(_ original: CGSize) -> CGSize {
		guard resolution > 0, min(original.width, original.height) > 0 else { return original }
		let scale = CGFloat(resolution) / min(original.width, original.height)
		func even(_ length: CGFloat) -> CGFloat { max(2, (length * scale / 2).rounded() * 2) }
		return CGSize(width: even(original.width), height: even(original.height))
	}

	func target(_ format: ExportFormat, size: CGSize, rate: Double) -> Int? {
		guard format.usesAAC, !format.isAudioOnly else { return nil }
		if quality == .custom && bitRate > 0 { return bitRate }
		if quality == .automatic {
			if format == .compactMP4 {
				return ExportFormat.compactVideoBitRate(width: size.width, height: size.height, frameRate: rate)
			}
			return max(1_000_000, Int(size.width * size.height * rate * 0.2))
		}
		// Reference targets in Mbps at 1080p30. Adjacent frames share
		// detail, so doubling frame rate needs less than twice the data.
		let base: Double = switch quality {
		case .smallest: 1.5
		case .smaller: 3
		case .balanced: 5
		case .high: 8
		case .veryHigh: 12
		case .maximum: 20
		default: 6
		}
		let pixels = size.width * size.height / (1920 * 1080)
		let mbps = base * (format.isHEVC ? 0.7 : 1) * pow(pixels, 0.9) * pow(rate / 30, 0.65)
		return max(250_000, min(500_000_000, Int((mbps * 10).rounded()) * 100_000))
	}

	static func interval(_ fps: Double) -> CMTime {
		for n in [24, 30, 60, 120] where abs(fps - Double(n) * 1000 / 1001) < 0.001 {
			return CMTime(value: 1001, timescale: Int32(n * 1000))
		}
		return CMTime(seconds: 1 / fps, preferredTimescale: 600000)
	}
}

nonisolated struct VideoExportContext {
	let size: CGSize
	let rate: Double
	let duration: Double
	var clip = false
	var hdr = false
	var ffmpeg = false
	var web = false
	var sourceBitRate: Double?
	var spatialBitRate: Double?
	static func audioRate(_ asset: AVAsset, rendered: Bool) async -> Double? {
		guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return nil }
		var total = 0.0
		for track in tracks {
			if rendered, let description = try? await track.load(.formatDescriptions).first,
				let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
				total += Double(pcm.mChannelsPerFrame) * pcm.mSampleRate * 32
			} else if let bits = try? await track.load(.estimatedDataRate), bits > 0 { total += Double(bits) }
		}
		return total > 0 ? total : nil
	}
	var estimateAsset: AVAsset?
	var start = CMTime.zero
	var preserveHDR = true

	func usesPreset(_ format: ExportFormat, video: VideoExportSettings, audio: AudioExportSettings) -> Bool {
		!web && !ffmpeg && !format.requiresCustomVideoWriter && video.applicable(to: format) == .automatic
			&& audio.applicable(to: format) == .automatic && !(hdr && preserveHDR && format.isHEVC)
	}

	@MainActor static func project(_ project: TrimatoProject, range: ProjectTimeRange?, hdr: Bool, web: Bool = false) -> Self? {
		guard project.hasTimelineVideo, let width = project.format.width, let height = project.format.height else { return nil }
		return .init(size: CGSize(width: width, height: height), rate: project.format.frameRate ?? 30,
			duration: (range?.duration ?? project.duration).seconds, hdr: hdr, web: web)
	}

	@MainActor static func inspect(_ asset: AVAsset, url: URL, duration: Double, ffmpeg: Bool) async -> Self? {
		if let track = try? await asset.loadTracks(withMediaType: .video).first,
			let dimensions = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
			let rect = CGRect(origin: .zero, size: dimensions).applying(transform)
			let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
			let hdr = (try? await VideoColorPolicy.resolve(asset: asset, preserveHDR: true)) == .hlg
			let bps = try? await track.load(.estimatedDataRate)
			if rect.width > 0 && rect.height > 0 {
				return .init(size: CGSize(width: rect.width.rounded(), height: rect.height.rounded()),
					rate: fps > 0 ? fps : 30, duration: duration, clip: true, hdr: hdr, ffmpeg: ffmpeg && !hdr,
					sourceBitRate: bps.map { Double($0) })
			}
		}
		guard let report = try? await FFmpegMediaProbe.inspect(url: url), let size = report.videoStream?.displaySize else { return nil }
		return .init(size: size, rate: report.frameRate ?? 30, duration: duration, clip: true,
			hdr: report.isHDR, ffmpeg: ffmpeg && !report.isHDR, sourceBitRate: Double(report.videoStream?.bitRate ?? ""))
	}
}

nonisolated extension VideoExportSettings {
	func composition(_ source: AVVideoComposition, format: ExportFormat, policy: VideoColorPolicy) throws -> AVVideoComposition {
		guard fps > 0 || format == .proRes4444 else { return source }
		guard let result = source.mutableCopy() as? AVMutableVideoComposition else { throw ExportFailure.videoConfiguration }
		if fps > 0 {
			result.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
			result.frameDuration = Self.interval(fps)
		}
		if format == .proRes4444 {
			result.instructions = try source.instructions.map { item in
				guard let instruction = item as? AVVideoCompositionInstruction else { throw ExportFailure.videoConfiguration }
				let layer = ImageBlendInstruction.wrapping(instruction, blends: (instruction as? ImageBlendInstruction)?.blends ?? [:])
				layer.straightAlphaSource = !transparency
				layer.backgroundColor = CGColor(gray: 0, alpha: transparency ? 0 : 1)
				if policy == .hlg { layer.outputColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)! }
				return layer
			}
			result.customVideoCompositorClass = ImageBlendCompositor.self
		}
		return result
	}
}
