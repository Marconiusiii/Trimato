import SwiftUI

/// Mixer percentages are edited in display units and stored as ratios.
struct AudioValueSlider: View {
	let label: String
	@Binding var value: Double
	let range: ClosedRange<Double>
	let step: Double
	let unit: String
	let identifier: String
	var percentRatio = false
	var spokenValue: ((Double) -> String)? = nil
	var onEditingChanged: ((Bool) -> Void)? = nil

	private var suffix: String {
		switch unit {
		case "percent": "%"
		case "seconds": " seconds"
		case "milliseconds": " ms"
		case "": percentRatio ? "%" : ""
		default: " " + unit
		}
	}

	private var descriptionForValue: ((Double) -> String)? {
		guard percentRatio, let spokenValue else { return nil }
		return { percent in
			let rounded = (percent * 1_000_000).rounded() / 1_000_000
			if rounded == rounded.rounded() { return spokenValue(rounded / 100) }
			let amount = abs(rounded).formatted(.number.precision(.fractionLength(0...6)))
			guard range.lowerBound < 0 else { return "\(amount) percent" }
			return "\(amount) percent \(rounded < 0 ? "left" : "right")"
		}
	}

	var body: some View {
		let factor = percentRatio ? 100.0 : 1.0
		let display = Binding<Double>(get: { value * factor }, set: { value = $0 / factor })
		ValueAdjustment(label: label, value: display,
			range: (range.lowerBound * factor)...(range.upperBound * factor),
			step: step * factor, unit: suffix, identifier: identifier,
			minimumDigits: unit == "dB" && step < 1 ? 1 : 0,
			spoken: descriptionForValue,
			editingChanged: onEditingChanged)
	}
}
