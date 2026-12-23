import AppKit
@testable import Trimato

@main struct AudioExportSettingsCheck {
	@MainActor static func main() throws {
		let context = AudioExportContext(duration: 5340, source: .init(sampleRate: 48000, channels: 2))
		let model = ExportFormatSelectionModel(selectedFormat: .h264QuickTime, hasCaptions: false)
		model.audioContext = context
		model.allFormats = [.h264QuickTime, .m4a, .wav, .flac, .original]
		precondition(model.selectedSettings == .automatic)
		for quality in AudioExportSettings.Quality.allCases {
			guard let preset = quality.preset else { continue }
			for rate in AudioExportCapabilities.rates {
				let choice = AudioExportSettings.preset(quality, sourceRate: rate)
				let encoded = try JSONEncoder().encode(choice)
				let decoded = try JSONDecoder().decode(AudioExportSettings.self, from: encoded)
				precondition(decoded == choice)
				let output = try choice.resolve(.init(sampleRate: Double(rate), channels: 2), format: .m4a)
				precondition(output.channels == preset.channels && choice.kbps == preset.kbps)
				precondition(AudioExportSizeEstimator.bytes(context, choice, .m4a) == Int64(5340 * 125 * preset.kbps))
			}
		}
		let mono = AudioExportContext(duration: 60, source: .init(sampleRate: 44100, channels: 1), mixed: true)
		let match = mono.selection(.init(quality: .custom, kbps: 96), format: .m4a)
		precondition(match.channels == .mono && match.sampleRate == 44100)
		precondition(mono.selection(.automatic, format: .m4a) == .automatic)
		precondition(AudioExportSizeEstimator.bytes(context, .automatic, .m4a) == 213600000)
		model.compressed = .preset(.standardSpeech, sourceRate: 48000)
		precondition(model.selectedSettings.channels == .mono)
		model.offersAudioChoice = true
		model.audioMode = .preserveSpatial
		precondition(model.selectedSettings == .automatic)
		model.audioOnly = true
		precondition(model.selectedSettings.kbps == 64 && model.audioMode == .highQualityStereo)
		model.selectedFormat = .wav
		precondition(model.selectedSettings == .automatic)
		model.lossless = .init(channels: .mono, sampleRate: 22050)
		precondition(AudioExportSizeEstimator.bytes(context, model.selectedSettings, .wav) == 5340 * 44100)
		model.audioOnly = false
		precondition(model.audioMode == .preserveSpatial && model.selectedSettings == .automatic)
		precondition(model.compressed.applicable(to: .original) == .automatic)
		let invalid = AudioExportSettings(quality: .custom, channels: .mono, sampleRate: 22050, kbps: 320)
		do { _ = try invalid.resolve(context.source, format: .m4a); preconditionFailure() }
		catch ExportFailure.audioConfiguration {}
		for rate in AudioExportCapabilities.rates {
			print(rate, AudioExportCapabilities.bitrates(rate, 1), AudioExportCapabilities.bitrates(rate, 2))
		}
		precondition(NSApp == nil)
		print("PASS presets, format switching, spatial preference, sizes and unsupported settings")
	}
}
