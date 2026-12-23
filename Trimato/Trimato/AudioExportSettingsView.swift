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

	private var defaults: AudioExportContext.Defaults { context.defaults(for: format) }
	private var shown: AudioExportSettings { context.displayed(settings, format: format) }
	private var automatic: Bool { format.usesAAC && settings == .automatic }

	private func selection<T>(_ key: WritableKeyPath<AudioExportSettings, T>, unknown: Bool = false) -> Binding<T?> {
		Binding(get: { unknown ? nil : shown[keyPath: key] }, set: { newValue in
			guard let newValue else { return }
			var copy = shown
			copy[keyPath: key] = newValue
			settings = context.custom(copy, format: format)
		})
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			if format.usesAAC {
				Picker("Audio quality", selection: Binding(get: { settings.quality }, set: { quality in
					if quality == .custom { settings = context.custom(shown, format: format) }
					else { settings = .preset(quality, sourceRate: rate) }
					expanded = quality == .custom
				})) {
					ForEach(AudioExportSettings.Quality.allCases, id: \.self) { quality in
						Text(quality == .automatic ? defaults.title : quality.title).tag(quality)
							.disabled(quality.preset.map { !AudioExportCapabilities.bitrates(48000, $0.channels).contains($0.kbps) } ?? false)
					}
				}
			}
			advancedSettings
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
			let unknownChannels = automatic && defaults.channels == nil
			Picker("Channels", selection: selection(\.channels, unknown: unknownChannels)) {
				if unknownChannels { Text("Automatic").tag(nil as AudioExportSettings.Channels?) }
				ForEach(AudioExportSettings.Channels.allCases, id: \.self) { channel in
					Text(channel == .match ? "Match source (\(matchChannels == 1 ? "mono" : "stereo"))" : channel.rawValue).tag(Optional(channel))
				}
			}
			let unknownRate = automatic && defaults.sampleRate == nil
			Picker("Sample rate", selection: selection(\.sampleRate, unknown: unknownRate)) {
				if unknownRate { Text("Automatic").tag(nil as Int?) }
				Text("Match source (\(rate.formatted()) Hz)").tag(Optional(0))
					.disabled(format.usesAAC && AudioExportCapabilities.bitrates(rate, shown.channels.count(context.source.channels)).isEmpty)
				ForEach(AudioExportCapabilities.rates, id: \.self) { hz in
					Text("\(hz.formatted()) Hz").tag(Optional(hz))
				}
			}
			if format.usesAAC {
				Picker("bitRate", selection: selection(\.kbps)) {
					if shown.kbps == 0 { Text(defaults.bitrateLabel).tag(Optional(0)) }
					ForEach(context.bitrateOptions(for: shown), id: \.self) { value in
						Text("\(value) kbps").tag(Optional(value))
					}
				}
			}
		}
	}
}
