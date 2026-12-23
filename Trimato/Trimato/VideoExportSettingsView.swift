import SwiftUI

struct VideoExportSettingsView: View {
	let context: VideoExportContext
	let format: ExportFormat
	let audio: AudioExportSettings
	@Binding var settings: VideoExportSettings
	@State private var expanded = false

	private var size: CGSize { settings.size(context.size) }
	private var rate: Double { settings.fps > 0 ? settings.fps : context.rate }
	private var match: String { context.clip ? "Match source" : "Match project" }

	private func dimensions(_ size: CGSize) -> String { "\(Int(size.width)) by \(Int(size.height))" }

	private func target(_ quality: VideoExportSettings.Quality) -> Int? {
		var choice = settings
		choice.quality = quality
		if quality == .automatic && (context.usesPreset(format, video: choice, audio: audio)
			|| (context.ffmpeg && choice == .automatic && format != .compactMP4)) { return nil }
		return choice.target(format, size: size, rate: rate)
	}

	private func mbps(_ bits: Int) -> String {
		"\((Double(bits) / 1_000_000).formatted(.number.precision(.fractionLength(0...2)))) Mbps"
	}

	private func title(_ quality: VideoExportSettings.Quality) -> String {
		if quality == .custom { return quality.rawValue }
		return "\(quality.rawValue) (\(target(quality).map(mbps) ?? "automatic bitRate"))"
	}

	private func fpsLabel(_ fps: Double) -> String {
		"\(fps.formatted(.number.precision(.fractionLength(0...3)))) fps"
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			if !format.isProRes {
				Picker("Video quality", selection: Binding(get: { settings.quality }, set: { value in
					if value == .custom {
						settings.bitRate = target(settings.quality) ?? target(.balanced) ?? 5_000_000
						expanded = true
					} else { settings.bitRate = 0 }
					settings.quality = value
				})) {
					ForEach(VideoExportSettings.Quality.allCases, id: \.self) { item in
						Text(title(item)).tag(item)
					}
				}
			}
			DisclosureGroup("Video settings", isExpanded: $expanded) {
				Picker("Resolution", selection: $settings.resolution) {
					Text("\(match) (\(dimensions(context.size)))").tag(0)
					ForEach(VideoExportCapabilities.resolutions, id: \.self) { shortSide in
						let output = VideoExportSettings(resolution: shortSide).size(context.size)
						let label = shortSide == 2160 ? "4K" : "\(shortSide)p"
						Text("\(label) (\(dimensions(output)))").tag(shortSide)
							.disabled(!VideoExportCapabilities.supports(format, size: output, fps: rate))
					}
				}
				Picker("Frame rate", selection: $settings.fps) {
					Text("\(match) (\(fpsLabel(context.rate)))").tag(0.0)
					ForEach(VideoExportCapabilities.rates, id: \.self) { fps in
						Text(fpsLabel(fps)).tag(fps)
							.disabled(!VideoExportCapabilities.supports(format, size: size, fps: fps))
					}
				}
				if !format.isProRes {
					let current = target(settings.quality) ?? 0
					Picker("Video bitRate", selection: Binding(get: { current }, set: { value in
						guard value > 0 else { return }
						settings.bitRate = value
						settings.quality = .custom
					})) {
						ForEach(Set(VideoExportCapabilities.bitRates + [current]).sorted(), id: \.self) { value in
							Text(value == 0 ? "Automatic" : mbps(value)).tag(value)
						}
					}
				}
				if context.hdr && format.supportsHDR {
					Toggle("Preserve HDR", isOn: Binding(get: { settings.preserveHDR ?? context.preserveHDR },
						set: { settings.preserveHDR = $0 == context.preserveHDR ? nil : $0 }))
				}
				if format == .proRes4444 {
					Toggle("Preserve transparency", isOn: $settings.transparency)
				}
			}
		}
		.pickerStyle(.menu)
	}
}
