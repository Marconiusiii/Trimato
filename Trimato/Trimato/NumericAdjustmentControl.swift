import SwiftUI
import AppKit

enum NumericSetting: String, CaseIterable {
	case duration = "Duration in Seconds"
	case scale = "Scale"
	case horizontal = "Horizontal Offset"
	case vertical = "Vertical Offset"
	case rotation = "Rotation"
	case opacity = "Opacity"

	var range: ClosedRange<Double> {
		switch self {
		case .duration: 0.01...86400
		case .scale: 0...400
		case .horizontal, .vertical: -200...200
		case .rotation: -180...180
		case .opacity: 0...100
		}
	}

	var unit: String {
		switch self {
		case .duration: ""
		case .rotation: "°"
		default: "%"
		}
	}

}

struct AdjustmentSpec {
	let rawValue: String
	let range: ClosedRange<Double>
	let step: Double
	let unit: String
	let identifier: String?
	var digits = 6
	var minimumDigits = 0
	var spoken: ((Double) -> String)?
	var snapDrag = true
	var image = false

	func formatter() -> NumberFormatter {
		let f = NumberFormatter()
		f.locale = .current
		f.numberStyle = .decimal
		f.usesGroupingSeparator = false
		f.maximumFractionDigits = digits
		f.minimumFractionDigits = minimumDigits
		return f
	}
}

@MainActor final class NumericValueCell: NSSliderCell {
	override func accessibilityValueDescription() -> String? {
		guard let slider = controlView as? NumericValueSlider else { return nil }
		return slider.setting.spoken?(slider.doubleValue) ?? slider.displayValue
	}

	override func accessibilityPerformIncrement() -> Bool {
		(controlView as? NumericValueSlider)?.adjust(1) ?? false
	}

	override func accessibilityPerformDecrement() -> Bool {
		(controlView as? NumericValueSlider)?.adjust(-1) ?? false
	}
}

@MainActor final class NumericValueSlider: NSSlider {
	var setting: AdjustmentSpec
	static func owns(_ event: NSEvent) -> Bool {
		guard event.window?.firstResponder is NumericValueSlider,
			event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
		return [36, 76, 123, 124, 125, 126, 51, 117].contains(event.keyCode)
	}

	let format: NumberFormatter
	var focusChanged: ((Bool) -> Void)?

	override func becomeFirstResponder() -> Bool {
		guard super.becomeFirstResponder() else { return false }
		focusChanged?(true)
		return true
	}

	override func resignFirstResponder() -> Bool {
		guard super.resignFirstResponder() else { return false }
		focusChanged?(false)
		return true
	}

	var enter: (() -> Bool)?
	var editingChanged: ((Bool) -> Void)?
	private(set) var dragging = false

	override func mouseDown(with event: NSEvent) {
		guard isEnabled else { return }
		dragging = true
		editingChanged?(true)
		defer {
			dragging = false
			editingChanged?(false)
		}
		super.mouseDown(with: event)
	}

	// Return belongs to the focused adjustment even in a sheet with a default button.
	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		if window?.firstResponder === self, event.keyCode == 36 || event.keyCode == 76,
			event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
			if !event.isARepeat { _ = enter?() }
			return true
		}
		return super.performKeyEquivalent(with: event)
	}

	init(_ setting: AdjustmentSpec) {
		self.setting = setting
		format = setting.formatter()
		super.init(frame: .zero)
		cell = NumericValueCell()
		minValue = setting.range.lowerBound
		maxValue = setting.range.upperBound
		doubleValue = setting.range.lowerBound
		isContinuous = true
		cell?.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Enter Value") { [weak self] in
			self?.enter?() ?? false
		}])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError() }

	override var acceptsFirstResponder: Bool { isEnabled }

	func formatted(_ value: Double) -> String {
		(format.string(from: NSNumber(value: value)) ?? String(value)) + setting.unit
	}

	var displayValue: String { formatted(doubleValue) }

	func parse(_ raw: String) -> Double? {
		var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		let suffix = setting.unit.trimmingCharacters(in: .whitespaces)
		if !suffix.isEmpty && text.hasSuffix(suffix) {
			text.removeLast(suffix.count)
			text = text.trimmingCharacters(in: .whitespaces)
		}
		let separator = format.decimalSeparator ?? "."
		if text.first == "−" {
			text = "-" + text.dropFirst()
		}
		let canonical = text.replacingOccurrences(of: separator, with: ".")
		guard (canonical.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0) <= setting.digits,
			canonical.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }),
			let value = Double(canonical), setting.range.contains(value) else { return nil }
		return value
	}

	@discardableResult
	func adjust(_ count: Int) -> Bool {
		guard isEnabled else { return false }
		let delta = Double(count) * setting.step
		let stepped = ((doubleValue + delta) * 1_000_000).rounded() / 1_000_000
		let next = max(minValue, min(maxValue, stepped))
		guard next != doubleValue else { return true }
		doubleValue = next
		sendAction(action, to: target)
		return true
	}

	override func keyDown(with event: NSEvent) {
		let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
		guard modifiers.subtracting(.shift).isEmpty else { super.keyDown(with: event); return }
		let steps = modifiers.contains(.shift) ? 10 : 1
		switch event.keyCode {
		case 123, 125: adjust(-steps)
		case 124, 126: adjust(steps)
		case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty:
			if !event.isARepeat { _ = enter?() }
		default: super.keyDown(with: event)
		}
	}
}

@MainActor final class NumericAdjustmentSession {
	weak var active: NumericAdjustmentRow?
	var pending = false

	func commit() -> Bool {
		active?.commit() ?? true
	}
}

@MainActor final class NumericReadout: NSTextField {
	var edit: (() -> Void)?

	override func resetCursorRects() {
		if isEnabled { addCursorRect(bounds, cursor: .iBeam) }
	}

	override func mouseDown(with event: NSEvent) {
		if isEnabled { edit?() }
	}
}

@MainActor final class NumericAdjustmentRow: NSObject, NSTextFieldDelegate {
	let slider: NumericValueSlider
	let title: NSTextField
	let readout = NumericReadout(frame: .zero)
	let returnCue = NSImageView()
	lazy var width = readout.widthAnchor.constraint(equalToConstant: 100)
	var changed: ((Double) -> Void)?
	var pendingChanged: (() -> Void)?
	var validation: ((String?) -> Void)?
	let slot = NSStackView()
	let session: NumericAdjustmentSession
	private var field: NSTextField?
	private var ending = false

	init(_ setting: AdjustmentSpec, session: NumericAdjustmentSession) {
		self.session = session
		slider = NumericValueSlider(setting)
		title = NSTextField(labelWithString: setting.rawValue)
		super.init()
		readout.alignment = .right
		readout.isEditable = false
		readout.isSelectable = false
		readout.isBezeled = true
		readout.usesSingleLineMode = true
		width.isActive = true
		readout.setAccessibilityElement(false)
		readout.cell?.setAccessibilityElement(false)
		readout.edit = { [weak self] in _ = self?.begin() }
		returnCue.setAccessibilityElement(false)
		returnCue.cell?.setAccessibilityElement(false)
		returnCue.widthAnchor.constraint(equalToConstant: 18).isActive = true
		slider.focusChanged = { [weak self] focused in
			self?.returnCue.image = focused ? NSImage(systemSymbolName: "return", accessibilityDescription: nil) : nil
		}
		slot.orientation = .horizontal
		slot.alignment = .centerY
		slot.spacing = 5
		slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
		slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
		title.setContentCompressionResistancePriority(.required, for: .horizontal)
		slider.cell?.setAccessibilityIdentifier(setting.identifier)
		slider.target = self
		slider.action = #selector(adjusted)
		slider.enter = { [weak self] in self?.begin() ?? false }
		showSlider()
	}

	func associate(_ control: NSControl) {
		guard let label = title.cell, let item = control.cell else { return }
		label.setAccessibilityServesAsTitleForUIElements([item])
		item.setAccessibilityTitleUIElement(label)
	}

	@objc private func adjusted() {
		if slider.dragging && slider.setting.snapDrag {
			let step = slider.setting.step
			let snapped = (slider.doubleValue / step).rounded() * step
			slider.doubleValue = min(slider.maxValue, max(slider.minValue, snapped))
		}
		refresh()
		changed?(slider.doubleValue)
	}

	func refresh() {
		let display = slider.displayValue
		if readout.stringValue != display { readout.stringValue = display }
	}

	private func showSlider() {
		associate(slider)
		refresh()
		slot.setViews([slider, readout, returnCue], in: .leading)
	}

	func begin() -> Bool {
		guard field == nil, let window = slider.window, slider.isEnabled else { return false }
		guard window.makeFirstResponder(nil) else { return false }
		let input = NSTextField(string: slider.displayValue)
		input.setContentHuggingPriority(.defaultLow, for: .horizontal)
		input.font = readout.font
		input.delegate = self
		input.setAccessibilityIdentifier(slider.setting.identifier)
		input.isAutomaticTextCompletionEnabled = false
		input.usesSingleLineMode = true
		field = input
		session.active = self
		associate(input)
		slot.setViews([input], in: .leading)
		slot.layoutSubtreeIfNeeded()
		window.recalculateKeyViewLoop()
		guard window.makeFirstResponder(input), let editor = input.currentEditor() else {
			finish(nil, restore: true)
			return false
		}
		editor.selectAll(nil)
		return true
	}

	private func validated(_ text: String) -> Double? {
		let result = slider.parse(text)
		if result == nil {
			let bounds = "\(slider.formatted(slider.minValue)) to \(slider.formatted(slider.maxValue))"
			validation?(slider.setting.digits == 0 ? "Enter a whole number from \(bounds)." :
				"Enter a value from \(bounds) with up to \(slider.setting.digits) decimal places.")
		}
		return result
	}

	private func finish(_ value: Double?, restore: Bool) {
		guard let input = field else { return }
		let window = input.window
		ending = true
		if let value { slider.doubleValue = value }
		input.delegate = nil
		input.abortEditing()
		field = nil
		session.active = nil
		session.pending = false
		validation?(nil)
		if let value { changed?(value) }
		pendingChanged?()
		showSlider()
		slot.layoutSubtreeIfNeeded()
		window?.recalculateKeyViewLoop()
		if restore { window?.makeFirstResponder(slider) }
		ending = false
	}

	func controlTextDidChange(_ notification: Notification) {
		session.pending = true
		validation?(nil)
		pendingChanged?()
	}

	func commit() -> Bool {
		guard let field else { return true }
		guard let value = validated(field.currentEditor()?.string ?? field.stringValue) else { return false }
		finish(value, restore: false)
		return true
	}

	func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
		switch command {
		case #selector(NSResponder.insertNewline(_:)):
			if let value = validated(textView.string) { finish(value, restore: true) }
		case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
			guard let value = validated(textView.string) else { return true }
			finish(value, restore: true)
			if command == #selector(NSResponder.insertBacktab(_:)) {
				slider.window?.selectPreviousKeyView(nil)
			} else {
				slider.window?.selectNextKeyView(nil)
			}
		case #selector(NSResponder.cancelOperation(_:)):
			finish(nil, restore: true)
		default: return false
		}
		return true
	}

	func control(_ control: NSControl, textShouldEndEditing editor: NSText) -> Bool {
		ending || validated(editor.string) != nil
	}

	func controlTextDidEndEditing(_ notification: Notification) {
		guard !ending, let input = field, let value = validated(input.stringValue) else { return }
		finish(value, restore: false)
	}
}

struct NumericAdjustmentControl: NSViewRepresentable {
	var setting: AdjustmentSpec
	@Binding var value: Double
	let session: NumericAdjustmentSession
	let pendingChanged: () -> Void
	let validation: (String?) -> Void
	var editingChanged: ((Bool) -> Void)?

	init(setting: NumericSetting, value: Binding<Double>, session: NumericAdjustmentSession,
		pendingChanged: @escaping () -> Void, validation: @escaping (String?) -> Void) {
		self.init(spec: AdjustmentSpec(rawValue: setting.rawValue, range: setting.range,
			step: setting == .duration ? 0.1 : 1, unit: setting.unit, identifier: nil,
			minimumDigits: setting == .duration ? 1 : 0, snapDrag: false, image: true),
			value: value, session: session, pendingChanged: pendingChanged, validation: validation)
	}

	init(spec: AdjustmentSpec, value: Binding<Double>, session: NumericAdjustmentSession,
		pendingChanged: @escaping () -> Void = {}, validation: @escaping (String?) -> Void,
		editingChanged: ((Bool) -> Void)? = nil) {
		self.setting = spec
		self._value = value
		self.session = session
		self.pendingChanged = pendingChanged
		self.validation = validation
		self.editingChanged = editingChanged
	}

	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
	@AppStorage(AppPreferenceKey.accentColor) private var accent = EditorAccent.teal

	func makeCoordinator() -> NumericAdjustmentRow {
		NumericAdjustmentRow(setting, session: session)
	}

	func makeNSView(context: Context) -> NSStackView {
		let row = context.coordinator
		let view = NSStackView(views: [row.title, row.slot])
		view.orientation = .horizontal
		view.alignment = .centerY
		view.spacing = 8
		return view
	}

	private var pointSize: CGFloat {
		NSFont.preferredFont(forTextStyle: .body).pointSize * textSize.scale
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSStackView, context: Context) -> CGSize? {
		let row = context.coordinator
		let minimum = row.title.intrinsicContentSize.width + row.width.constant + 106
		let stacked = nsView.orientation == .vertical
		let needed = stacked ? max(row.title.intrinsicContentSize.width, row.width.constant + 98) : minimum
		let height = max(26, ceil(pointSize * 1.4) + 8)
		return CGSize(width: max(needed, proposal.width ?? needed),
			height: stacked ? height + row.title.intrinsicContentSize.height + nsView.spacing : height)
	}

	func updateNSView(_ view: NSStackView, context: Context) {
		let row = context.coordinator
		row.changed = { value = $0 }
		row.pendingChanged = pendingChanged
		row.validation = validation
		row.title.font = .systemFont(ofSize: pointSize)
		let font = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .regular)
		row.readout.font = font
		if row.slider.setting.digits != setting.digits || row.slider.setting.minimumDigits != setting.minimumDigits {
			row.slider.format.minimumFractionDigits = setting.minimumDigits
			row.slider.format.maximumFractionDigits = setting.digits
		}
		if row.title.stringValue != setting.rawValue { row.title.stringValue = setting.rawValue }
		row.slider.setting = setting
		row.slider.editingChanged = editingChanged
		if row.slider.minValue != setting.range.lowerBound { row.slider.minValue = setting.range.lowerBound }
		if row.slider.maxValue != setting.range.upperBound { row.slider.maxValue = setting.range.upperBound }
		let sample: String
		if setting.image {
			sample = setting.unit.isEmpty ? "86400.000000" : "-200.000000%"
		} else {
			let magnitude = max(abs(setting.range.lowerBound), abs(setting.range.upperBound))
			let sign = setting.range.lowerBound < 0 ? "-" : ""
			let decimals = setting.digits > 0 ? "." + String(repeating: "0", count: setting.digits) : ""
			sample = sign + String(format: "%.0f", magnitude) + decimals + setting.unit
		}
		let width = ceil((sample as NSString).size(withAttributes: [.font: font]).width) + 12
		if row.width.constant != width { row.width.constant = width }
		let stacked = !setting.image && (row.title.intrinsicContentSize.width + width + 106 > 320)
		if stacked != (view.orientation == .vertical) {
			view.orientation = stacked ? .vertical : .horizontal
			view.alignment = stacked ? .leading : .centerY
			view.spacing = stacked ? 3 : 8
		}
		row.slider.trackFillColor = NSColor(named: accent.assetName)
		row.slider.isEnabled = context.environment.isEnabled
		row.readout.isEnabled = context.environment.isEnabled
		if row.slider.doubleValue != value { row.slider.doubleValue = value }
		row.refresh()
	}
}

/// Uses the same native slider and temporary text editor as the Image Cutting Board.
struct ValueAdjustment: View {
	let label: String
	@Binding var value: Double
	let range: ClosedRange<Double>
	let step: Double
	var unit = ""
	var identifier: String? = nil
	var digits = 6
	var minimumDigits = 0
	var spoken: ((Double) -> String)? = nil
	var editingChanged: ((Bool) -> Void)? = nil
	@State private var session = NumericAdjustmentSession()
	@State private var error: String?

	var body: some View {
		VStack(alignment: .leading, spacing: 4) {
			NumericAdjustmentControl(spec: AdjustmentSpec(rawValue: label, range: range, step: step,
				unit: unit, identifier: identifier, digits: digits, minimumDigits: minimumDigits, spoken: spoken),
				value: $value, session: session, validation: { error = $0 }, editingChanged: editingChanged)
				.id(identifier ?? label)
			if let error {
				Text(error).editorFont(.body).fixedSize(horizontal: false, vertical: true)
			}
		}
	}
}
