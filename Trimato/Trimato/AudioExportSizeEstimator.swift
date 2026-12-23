import Foundation

nonisolated enum AudioExportSizeEstimator {
	static func bytes(_ context: AudioExportContext, _ choice: AudioExportSettings, _ format: ExportFormat) -> Int64? {
		guard format != .original, context.duration > 0 else { return nil }
		let settings = choice.applicable(to: format)
		let source = context.source
		let bits: Double
		if !format.usesAAC {
			let rate = settings.sampleRate == 0 ? source.sampleRate : Double(settings.sampleRate)
			let channels = settings == .automatic && context.mixed ? 2 : settings.channels.count(source.channels)
			bits = rate * Double(channels * (format == .wav ? 16 : 24))
		} else if settings != .automatic {
			bits = Double(settings.kbps * 1000)
		} else {
			guard let target = context.defaults(for: format).bitsPerSecond else { return nil }
			bits = Double(target)
		}
		return Int64(exactly: (bits * context.duration / 8).rounded())
	}
}
