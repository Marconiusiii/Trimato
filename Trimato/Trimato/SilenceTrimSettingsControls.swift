import SwiftUI

struct SilenceTrimSettingsControls: View {
    @Binding var settings: SilenceTrimSettings

    var body: some View {
        Group {
            AudioValueSlider(label: "Quiet level", value: $settings.thresholdDB,
                range: -90...0, step: 1, unit: "dB", identifier: "trimato.silence.quiet-level",
                preservesStep: true, spokenValue: { "\($0.formatted(.number.precision(.fractionLength(0)))) dB" })
            AudioValueSlider(label: "Shortest pause to trim", value: $settings.minimumPause,
                range: 0.05...max(10, settings.minimumPause.rounded(.up) + 1), step: 0.05,
                unit: "seconds", identifier: "trimato.silence.shortest-pause",
                preservesStep: true, spokenValue: Self.seconds)
            AudioValueSlider(label: "Keep this much of each pause", value: $settings.retainedPause,
                range: 0...max(10, settings.retainedPause.rounded(.up) + 1), step: 0.05,
                unit: "seconds", identifier: "trimato.silence.retained-pause",
                preservesStep: true, spokenValue: Self.seconds)
        }
    }

    nonisolated private static func seconds(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(0...2)))) seconds"
    }

}
