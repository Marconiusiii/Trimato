import AVFoundation

nonisolated extension ExportFormat {
	var usesAAC: Bool {
		[.m4a, .compactMP4, .h264MP4, .h264QuickTime, .hevcMP4, .hevcMovie].contains(self)
	}
}

nonisolated struct AudioExportSettings: Codable, Equatable, Sendable {
	enum Quality: String, Codable, CaseIterable, Sendable {
		case automatic, compactSpeech, standardSpeech, podcast, standard, high, veryHigh, maximum, custom
		var preset: (name: String, kbps: Int, channels: Int)? {
			switch self {
			case .compactSpeech: ("Speech, compact", 48, 1)
			case .standardSpeech: ("Speech, standard", 64, 1)
			case .podcast: ("Podcast", 96, 1)
			case .standard: ("Standard", 128, 2)
			case .high: ("High", 192, 2)
			case .veryHigh: ("Very high", 256, 2)
			case .maximum: ("Maximum", 320, 2)
			default: nil
			}
		}
		var title: String {
			guard let preset else { return self == .automatic ? "Default" : "Custom" }
			return "\(preset.name) (\(preset.kbps) kbps, \(preset.channels == 1 ? "mono" : "stereo"))"
		}
	}
	enum Channels: String, Codable, CaseIterable, Sendable {
		case match = "Match source", mono = "Mono", stereo = "Stereo"
		func count(_ original: Int) -> Int { self == .match ? original : (self == .mono ? 1 : 2) }
	}
	var quality: Quality = .automatic
	var channels: Channels = .match
	var sampleRate = 0
	var kbps = 0
	static let automatic = Self()

	func applicable(to format: ExportFormat) -> Self {
		guard format != .original else { return .automatic }
		if format.usesAAC { return quality == .automatic ? .automatic : self }
		return Self(channels: channels, sampleRate: sampleRate)
	}

	static func preset(_ quality: Quality, sourceRate: Int) -> Self {
		guard let preset = quality.preset else { return .automatic }
		let match = AudioExportCapabilities.bitrates(sourceRate, preset.channels).contains(preset.kbps)
		return Self(quality: quality, channels: preset.channels == 1 ? .mono : .stereo,
			sampleRate: match ? 0 : 48000, kbps: preset.kbps)
	}

	func resolve(_ source: AudioProcessingFormat, format: ExportFormat) throws -> AudioProcessingFormat {
		let rate = sampleRate == 0 ? Int(source.sampleRate.rounded()) : sampleRate
		let count = channels.count(source.channels)
		guard (1...2).contains(source.channels), (1...2).contains(count), rate > 0,
			sampleRate == 0 || AudioExportCapabilities.rates.contains(rate),
			!format.usesAAC || AudioExportCapabilities.bitrates(rate, count).contains(kbps)
			else { throw ExportFailure.audioConfiguration }
		return AudioProcessingFormat(sampleRate: Double(rate), channels: count)
	}
}

nonisolated struct AudioExportContext: Sendable {
	let duration: Double
	let source: AudioProcessingFormat
	var ffmpeg = false
	var mixed = false
	var web = false
	var hdr = false
	var nativeVideo = false
	var projectMix = false
	var videoWriter = false

	// A preset export session controls its final encoding. Only advertise
	// numeric targets when the chosen writer actually supplies them.
	struct Defaults {
		let channels: Int?
		let sampleRate: Int?
		let bitsPerSecond: Int?

		var bitrateLabel: String {
			guard let bitsPerSecond else { return "Automatic" }
			return "\((Double(bitsPerSecond) / 1000).formatted()) kbps"
		}

		var title: String {
			let rate = bitsPerSecond == nil ? "automatic bitRate" : bitrateLabel
			let layout = channels.map { $0 == 1 ? ", mono" : ", stereo" } ?? ""
			return "Default (\(rate)\(layout))"
		}
	}

	func defaults(for format: ExportFormat) -> Defaults {
		let channels = mixed && format.isAudioOnly ? 2 : source.channels
		let rate = Int(source.sampleRate.rounded())
		guard format.usesAAC else {
			return Defaults(channels: channels, sampleRate: rate, bitsPerSecond: nil)
		}
		if ffmpeg && (format.isAudioOnly || !nativeVideo) {
			let target = format == .compactMP4 ? 160000 : 320000
			return Defaults(channels: channels, sampleRate: rate, bitsPerSecond: min(target, rate * 6 * channels))
		}
		let writer = videoWriter || format == .m4a || format == .compactMP4 || (web && format == .h264MP4)
			|| (hdr && (format == .hevcMP4 || format == .hevcMovie))
		guard writer, let audio = try? AudioProcessingFormat(sampleRate: source.sampleRate, channels: channels).forAAC() else {
			return Defaults(channels: projectMix ? 2 : nil, sampleRate: nil, bitsPerSecond: nil)
		}
		return Defaults(channels: channels, sampleRate: Int(audio.sampleRate),
			bitsPerSecond: format == .compactMP4 ? min(audio.aacBitRate, 160000) : audio.aacBitRate)
	}

	// Display defaults without replacing the stored automatic choice. Zero
	// represents an automatic or non-menu target until the user edits it.
	func displayed(_ choice: AudioExportSettings, format: ExportFormat) -> AudioExportSettings {
		guard format.usesAAC, choice == .automatic else { return choice }
		let info = defaults(for: format)
		var value = choice
		if let count = info.channels { value.channels = count == 1 ? .mono : .stereo }
		if let rate = info.sampleRate, AudioExportCapabilities.rates.contains(rate) { value.sampleRate = rate }
		if let bits = info.bitsPerSecond, bits.isMultiple(of: 1000), rates(for: value).contains(bits / 1000) {
			value.kbps = bits / 1000
		}
		return value
	}

	func rates(for value: AudioExportSettings) -> [Int] {
		AudioExportCapabilities.bitrates(value.sampleRate == 0 ? Int(source.sampleRate.rounded()) : value.sampleRate,
			value.channels.count(source.channels))
	}

	// A preset can accept a source rate that the custom AAC encoder
	// cannot use. Offer the same fallback rate as the Custom choice.
	func bitrateOptions(for value: AudioExportSettings) -> [Int] {
		let available = rates(for: value)
		if !available.isEmpty { return available }
		return AudioExportCapabilities.bitrates(48000, value.channels.count(source.channels))
	}

	func custom(_ next: AudioExportSettings, format: ExportFormat) -> AudioExportSettings {
		guard format.usesAAC else { return next }
		var value = next
		value.quality = .custom
		if rates(for: value).isEmpty { value.sampleRate = 48000 }
		let fallback = value.channels.count(source.channels) == 1 ? 96000 : 192000
		let target = value.kbps > 0 ? value.kbps * 1000 : (defaults(for: format).bitsPerSecond ?? fallback)
		value.kbps = rates(for: value).min { abs($0 * 1000 - target) < abs($1 * 1000 - target) } ?? 0
		return value
	}

	@concurrent static func inspect(_ url: URL) async -> AudioProcessingFormat? {
		if let track = try? await AudioProcessingFormat.selectedTrack(in: AVURLAsset(url: url)),
			let format = try? await AudioProcessingFormat.inspect(tracks: [track], stereoMix: false) { return format }
		guard let stream = try? await FFmpegMediaProbe.inspect(url: url).audioStream,
			let rate = Double(stream.sampleRate ?? ""), rate.isFinite, rate > 0, rate <= 768000, let channels = stream.channels,
			(1...2).contains(channels) else { return nil }
		return AudioProcessingFormat(sampleRate: rate, channels: channels)
	}

	@MainActor static func project(_ project: TrimatoProject, urls: [UUID: URL], range: ProjectTimeRange?) async -> Self? {
		guard project.hasTimelineAudio else { return nil }
		var formats: [AudioProcessingFormat] = []
		let ids = Set(project.tracks.filter { $0.kind == .audio }.flatMap(\.clips).map(\.assetID))
		for id in ids {
			guard let url = urls[id] else { continue }
			if let format = await inspect(url) { formats.append(format) }
		}
		return Self(duration: (range?.duration ?? project.duration).seconds,
			source: (try? AudioProcessingFormat.select(formats, stereoMix: true)) ?? .init(sampleRate: 48000, channels: 2), projectMix: true)
	}

	// A standalone mixer can have a temporary stereo working track for mono media.
	func selection(_ choice: AudioExportSettings, format: ExportFormat) -> AudioExportSettings {
		var result = choice.applicable(to: format)
		if result != .automatic, result.channels == .match {
			result.channels = source.channels == 1 ? .mono : .stereo
		}
		if result != .automatic, result.sampleRate == 0, AudioExportCapabilities.rates.contains(Int(source.sampleRate)) {
			result.sampleRate = Int(source.sampleRate)
		}
		return result
	}
}
