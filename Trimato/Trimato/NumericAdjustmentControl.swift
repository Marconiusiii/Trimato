import SwiftUI
import AppKit

enum NumericSetting: String, CaseIterable {
	case duration = "Duration in Seconds"
	case scale = "Scale"
	case horizontal = "Horizontal Offset"
	case vertical = "Vertical Offset"
	case rotation = "Rotation"
	case opacity = "Opacity"

	var initial: Double {
		switch self {
		case .duration: 5
		case .scale, .opacity: 100
		default: 0
		}
	}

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

	func formatter() -> NumberFormatter {
		let f = NumberFormatter()
		f.locale = .current
		f.numberStyle = .decimal
		f.usesGroupingSeparator = false
		f.maximumFractionDigits = 6
		f.minimumFractionDigits = self == .duration ? 1 : 0
		return f
	}
}

@MainActor final class NumericValueCell: NSSliderCell {
	override func accessibilityValueDescription() -> String? {
		(controlView as? NumericValueSlider)?.displayValue
	}

	override func accessibilityPerformIncrement() -> Bool {
		(controlView as? NumericValueSlider)?.adjust(1) ?? false
	}

	override func accessibilityPerformDecrement() -> Bool {
		(controlView as? NumericValueSlider)?.adjust(-1) ?? false
	}
}

@MainActor final class NumericValueSlider: NSSlider {
	let setting: NumericSetting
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

	init(_ setting: NumericSetting) {
		self.setting = setting
		format = setting.formatter()
		super.init(frame: .zero)
		cell = NumericValueCell()
		minValue = setting.range.lowerBound
		maxValue = setting.range.upperBound
		doubleValue = setting.initial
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
		if !setting.unit.isEmpty && text.hasSuffix(setting.unit) {
			text.removeLast()
			text = text.trimmingCharacters(in: .whitespaces)
		}
		let separator = format.decimalSeparator ?? "."
		if text.first == "−" {
			text = "-" + text.dropFirst()
		}
		let canonical = text.replacingOccurrences(of: separator, with: ".")
		guard (canonical.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0) <= 6,
			canonical.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }),
			let value = Double(canonical), setting.range.contains(value) else { return nil }
		return value
	}

	@discardableResult
	func adjust(_ count: Int) -> Bool {
		guard isEnabled else { return false }
		let delta = Double(count) / (setting == .duration ? 10 : 1)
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

	init(_ setting: NumericSetting, session: NumericAdjustmentSession) {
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
		refresh()
		changed?(slider.doubleValue)
	}

	func refresh() {
		readout.stringValue = slider.displayValue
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
			validation?("Enter a value from \(slider.formatted(slider.minValue)) to \(slider.formatted(slider.maxValue)) with up to 6 decimal places.")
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
	let setting: NumericSetting
	@Binding var value: Double
	let session: NumericAdjustmentSession
	let pendingChanged: () -> Void
	let validation: (String?) -> Void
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
		return CGSize(width: max(minimum, proposal.width ?? minimum), height: max(26, ceil(pointSize * 1.4) + 8))
	}

	func updateNSView(_ view: NSStackView, context: Context) {
		let row = context.coordinator
		row.changed = { value = $0 }
		row.pendingChanged = pendingChanged
		row.validation = validation
		row.title.font = .systemFont(ofSize: pointSize)
		let font = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .regular)
		row.readout.font = font
		let sample: NSString = setting == .duration ? "86400.000000" : "-200.000000%"
		row.width.constant = ceil(sample.size(withAttributes: [.font: font]).width) + 12
		row.slider.trackFillColor = NSColor(named: accent.assetName)
		row.slider.isEnabled = context.environment.isEnabled
		row.readout.isEnabled = context.environment.isEnabled
		if row.slider.doubleValue != value { row.slider.doubleValue = value }
		row.refresh()
	}
}
