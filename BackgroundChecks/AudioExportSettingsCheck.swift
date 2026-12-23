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
		precondition(context.defaults(for: .h264MP4).title == "Default (automatic bitRate)")
		precondition(context.defaults(for: .compactMP4).title == "Default (160 kbps, stereo)")
		precondition(context.defaults(for: .m4a).title == "Default (320 kbps, stereo)")
		precondition(mono.defaults(for: .m4a).bitsPerSecond == 308700)
		precondition(mono.displayed(.automatic, format: .m4a).channels == .stereo)
		precondition(AudioExportSizeEstimator.bytes(context, .automatic, .h264MP4) == nil)
		var project = context
		project.projectMix = true
		precondition(project.defaults(for: .h264MP4).title == "Default (automatic bitRate, stereo)")
		project.web = true
		precondition(project.defaults(for: .h264MP4).bitsPerSecond == 320000)
		precondition(AudioExportSizeEstimator.bytes(project, .automatic, .h264MP4) == 213600000)
		project.hdr = true
		precondition(project.defaults(for: .hevcMovie).bitsPerSecond == 320000)
		let highRate = AudioExportContext(duration: 10, source: .init(sampleRate: 96000, channels: 1))
		let movie = highRate.displayed(.automatic, format: .h264MP4)
		precondition(highRate.bitrateOptions(for: movie).contains(64))
		var edited = movie
		edited.kbps = 64
		let adjusted = highRate.custom(edited, format: .h264MP4)
		precondition(adjusted.sampleRate == 48000 && adjusted.kbps == 64)
		let shown = highRate.displayed(.automatic, format: .m4a)
		precondition(shown.channels == .mono && shown.sampleRate == 48000 && shown.kbps == 160)
		for format in ExportFormat.projectFormats where format.usesAAC {
			let display = context.displayed(.automatic, format: format)
			precondition(context.selection(display, format: format) == .automatic)
			for index in 0...2 {
				var changed = display
				switch index {
				case 0: changed.channels = .mono
				case 1: changed.sampleRate = 22050
				default: changed.kbps = 128
				}
				let custom = context.custom(changed, format: format)
				precondition(custom.quality == .custom)
				_ = try custom.resolve(context.source, format: format)
			}
		}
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
