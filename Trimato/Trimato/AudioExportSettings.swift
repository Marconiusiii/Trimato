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
			source: (try? AudioProcessingFormat.select(formats, stereoMix: true)) ?? .init(sampleRate: 48000, channels: 2))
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
