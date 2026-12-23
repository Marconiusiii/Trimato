import SwiftUI

struct AudioExportSettingsView: View {
	let context: AudioExportContext
	let format: ExportFormat
	@Binding var settings: AudioExportSettings
	@State private var expanded = false

	private var matchChannels: Int {
		context.mixed && !format.usesAAC && settings == .automatic ? 2 : context.source.channels
	}

	private var rate: Int { Int(context.source.sampleRate.rounded()) }

	private func rates(for value: AudioExportSettings) -> [Int] {
		AudioExportCapabilities.bitrates(value.sampleRate == 0 ? rate : value.sampleRate,
			value.channels.count(context.source.channels))
	}

	private func update(_ next: AudioExportSettings) {
		var value = next
		if format.usesAAC {
			value.quality = .custom
			if rates(for: value).isEmpty { value.sampleRate = 48000 }
			let target = value.kbps > 0 ? value.kbps : (value.channels.count(context.source.channels) == 1 ? 96 : 192)
			value.kbps = rates(for: value).min { abs($0 - target) < abs($1 - target) } ?? 0
		}
		settings = value
	}

	private func selection<T>(_ key: WritableKeyPath<AudioExportSettings, T>) -> Binding<T> {
		Binding(get: { settings[keyPath: key] }, set: { newValue in
			var copy = settings
			copy[keyPath: key] = newValue
			update(copy)
		})
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			if format.usesAAC {
				Picker("Audio quality", selection: Binding(get: { settings.quality }, set: { quality in
					if quality == .custom { update(settings) }
					else { settings = .preset(quality, sourceRate: rate) }
					expanded = quality == .custom
				})) {
					ForEach(AudioExportSettings.Quality.allCases, id: \.self) { quality in
						Text(quality.title).tag(quality)
							.disabled(quality.preset.map { !AudioExportCapabilities.bitrates(48000, $0.channels).contains($0.kbps) } ?? false)
					}
				}
			}
			if !format.usesAAC || settings.quality != .automatic {
				advancedSettings
			}
			if let bytes = AudioExportSizeEstimator.bytes(context, settings, format) {
				let lossless = format == .flac || format == .m4aAppleLossless
				let label = lossless ? "Size before compression" : (format.isAudioOnly ? "Estimated file size" : "Estimated audio size")
				let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
				Text("\(label), \(size)")
			}
		}
		.pickerStyle(.menu)
	}

	private var advancedSettings: some View {
		DisclosureGroup("Audio settings", isExpanded: $expanded) {
			Picker("Channels", selection: selection(\.channels)) {
				ForEach(AudioExportSettings.Channels.allCases, id: \.self) { channel in
					Text(channel == .match ? "Match source (\(matchChannels == 1 ? "mono" : "stereo"))" : channel.rawValue).tag(channel)
				}
			}
			Picker("Sample rate", selection: selection(\.sampleRate)) {
				Text("Match source (\(rate.formatted()) Hz)").tag(0)
					.disabled(format.usesAAC && AudioExportCapabilities.bitrates(rate, settings.channels.count(context.source.channels)).isEmpty)
				ForEach(AudioExportCapabilities.rates, id: \.self) { hz in
					Text("\(hz.formatted()) Hz").tag(hz)
				}
			}
			if format.usesAAC {
				Picker("bitRate", selection: selection(\.kbps)) {
					ForEach(rates(for: settings), id: \.self) { value in
						Text("\(value) kbps").tag(value)
					}
				}
			}
		}
	}
}
