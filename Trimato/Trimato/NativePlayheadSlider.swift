import AppKit
import SwiftUI
import OSLog

/// Playback redraws the native cell independently of deliberate slider actions.
/// The accessible timecode remains settled until movement finishes.
struct NativePlayheadSlider: NSViewRepresentable {
    @Binding var value: Double
    let step: Double
    let label: String
    let identifier: String
    let spokenValue: (Double) -> String
    let feedback: TimecodeFeedback
    var isMoving: () -> Bool = { false }
    var announcesValueChanges: () -> Bool = { true }
	var playheadUpdateRevision = 0
	var onPlayheadUpdated: ((Int) -> Void)? = nil
    var clipEntry: ClipEditorEntryRequest? = nil
    var onWindowReady: ((NSSlider) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> PlayheadSlider {
        let slider = PlayheadSlider()
        slider.cell = PlayheadCell()
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.configureEntry(clipEntry)
        slider.onWindowReady = onWindowReady
        return slider
    }

    func updateNSView(_ slider: PlayheadSlider, context: Context) {
        context.coordinator.value = $value
        slider.isEnabled = isEnabled
        slider.frameStep = step.isFinite && step > 0 ? min(step, 1) : 1
        let fraction = value.isFinite ? min(max(value, 0), 1) : 0
        slider.updatePlaybackValue(fraction)
        guard let cell = slider.cell as? PlayheadCell else { return }
        cell.updateSpokenValue(format: spokenValue, feedback: feedback, isMoving: isMoving,
                              announcesValueChanges: announcesValueChanges)
        if cell.accessibilityLabel() != label { cell.setAccessibilityLabel(label) }
        if cell.accessibilityIdentifier() != identifier { cell.setAccessibilityIdentifier(identifier) }
        slider.configureEntry(clipEntry)
		if let onPlayheadUpdated, context.coordinator.reportedRevision != playheadUpdateRevision {
			let revision = playheadUpdateRevision
			context.coordinator.reportedRevision = revision
			DispatchQueue.main.async { onPlayheadUpdated(revision) }
		}
    }

    static func dismantleNSView(_ slider: PlayheadSlider, coordinator: Coordinator) {
        slider.dismantleEntry()
        (slider.cell as? PlayheadCell)?.cancelPendingValue()
    }

    final class Coordinator: NSObject {
        var value: Binding<Double>
		var reportedRevision = 0
        init(value: Binding<Double>) { self.value = value }
        @objc func changed(_ slider: NSSlider) {
            (slider.cell as? PlayheadCell)?.beginAdjustment()
            value.wrappedValue = slider.doubleValue
        }
    }

    final class PlayheadSlider: NSSlider {
        var onWindowReady: ((NSSlider) -> Void)?
        private var windowReadyTask: Task<Void, Never>?
        var frameStep = 1.0
        weak var entryFocus: ClipEditorEntryFocus?
        private var attachment: Task<Void, Never>?
        private var dismantled = false

        func configureEntry(_ request: ClipEditorEntryRequest?) {
            guard !dismantled else { return }
            let changedOwner = entryFocus !== request?.owner
            if changedOwner {
                attachment?.cancel()
                entryFocus?.disconnect(slider: self)
                entryFocus = request?.owner
            }
            if let request { request.owner.update(request, slider: self) }
            guard changedOwner, request != nil else { return }
            // A reused view may already have a window. Resolve it outside SwiftUI's
            // update callback, which can run reentrantly during NSWindow deallocation.
            attachment = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, !self.dismantled else { return }
                self.attachment = nil
                self.entryFocus?.attach(self.window, slider: self)
            }
        }

        func dismantleEntry() {
            dismantled = true
            windowReadyTask?.cancel()
            attachment?.cancel()
            attachment = nil
            entryFocus?.disconnect(slider: self)
            entryFocus = nil
        }

        #if DEBUG
        override func becomeFirstResponder() -> Bool {
            ClipEntryDiagnostics.record("slider.become.begin \(ClipEntryDiagnostics.identity(self)) \(ClipEntryDiagnostics.window(window))")
            let accepted = super.becomeFirstResponder()
            ClipEntryDiagnostics.record("slider.become.end accepted=\(accepted) \(ClipEntryDiagnostics.window(window))")
            if entryFocus != nil { ClipEntryDiagnostics.snapshot(self) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            ClipEntryDiagnostics.record("slider.resign accepted=\(accepted) \(ClipEntryDiagnostics.identity(self)) \(ClipEntryDiagnostics.window(window))")
            return accepted
        }

        override func setAccessibilityFocused(_ focused: Bool) {
            ClipEntryDiagnostics.record("slider.axFocus=\(focused) \(ClipEntryDiagnostics.identity(self))")
            super.setAccessibilityFocused(focused)
        }
        #endif

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            attachment?.cancel()
            attachment = nil
            entryFocus?.detachFromWindow(slider: self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !dismantled else { return }
            entryFocus?.attach(window, slider: self)
            windowReadyTask?.cancel()
            if let window, onWindowReady != nil {
                windowReadyTask = Task { @MainActor [weak self, weak window] in
                    await Task.yield()
                    guard !Task.isCancelled, let self, let window, self.window === window else { return }
                    self.onWindowReady?(self)
                }
            }
            ClipEntryDiagnostics.record("slider.windowChanged \(ClipEntryDiagnostics.identity(self)) \(ClipEntryDiagnostics.window(window))")
        }

        func updatePlaybackValue(_ fraction: Double) {
            guard let cell = cell as? PlayheadCell, cell.doubleValue != fraction else { return }
            // A clock tick is a presentation update, not a control action. Keep
            // the native cell's geometry current without using NSControl's
            // value setter. Its accessible value is settled separately below.
            cell.doubleValue = fraction
            needsDisplay = true
        }

        func adjustFrame(forward: Bool) -> Bool {
            guard isEnabled else { return false }
            let next = min(max(doubleValue + (forward ? frameStep : -frameStep), minValue), maxValue)
            guard next != doubleValue else { return true }
            (cell as? PlayheadCell)?.beginAdjustment()
            doubleValue = next
            sendAction(action, to: target)
            return true
        }
    }

    final class PlayheadCell: NSSliderCell {
        private var format: (Double) -> String = { _ in "" }
        private var isMoving: () -> Bool = { false }
        private var feedback = TimecodeFeedback.whenStopped
        private var settledValue = ""
        private var adjustmentPending = false
        private var lastFraction: Double?
        private var lastFormattedValue: String?
        private var wasMoving = false
        private var pendingValue: Task<Void, Never>?
        private var pendingValueShouldNotify = false
        private var announcesValueChanges: () -> Bool = { true }

        #if DEBUG
        override func setAccessibilityFocused(_ focused: Bool) {
            ClipEntryDiagnostics.record("cell.axFocus=\(focused) \(ClipEntryDiagnostics.identity(self)) control=\(ClipEntryDiagnostics.identity(controlView))")
            super.setAccessibilityFocused(focused)
        }
        #endif

        func cancelPendingValue() {
            pendingValue?.cancel()
            pendingValue = nil
            pendingValueShouldNotify = false
        }

        func beginAdjustment() {
            cancelPendingValue()
            // Keep the last readable value throughout the seek. Clearing it
            // briefly makes the focused slider alternate between value/no value.
            adjustmentPending = true
        }

        func updateSpokenValue(format: @escaping (Double) -> String,
                               feedback: TimecodeFeedback, isMoving: @escaping () -> Bool,
                               announcesValueChanges: @escaping () -> Bool = { true }) {
            self.announcesValueChanges = announcesValueChanges
            let initial = lastFraction == nil && lastFormattedValue == nil
            let preferenceChanged = self.feedback != feedback
            self.format = format
            self.feedback = feedback
            self.isMoving = isMoving
            let moving = isMoving()
            let fraction = doubleValue
            let formatted = moving ? nil : format(fraction)
			let shouldAnnounce = announcesValueChanges()
            let movementFinished = wasMoving && !moving
            let changed = lastFraction != fraction || lastFormattedValue != formatted
                || wasMoving != moving || preferenceChanged || adjustmentPending
            lastFraction = fraction
            lastFormattedValue = formatted
            wasMoving = moving
			guard changed || (!shouldAnnounce && pendingValue != nil) else { return }
            if !moving {
                ClipEntryDiagnostics.record("playhead.valueChanged focused=\(isAccessibilityFocused()) \(ClipEntryDiagnostics.window(controlView?.window))")
            }
            let continuingNotification = pendingValueShouldNotify
            cancelPendingValue()
            guard feedback == .whenStopped else {
                // An empty description preserves On Demand without exposing the
                // continuously changing numeric fraction as fallback speech.
                settledValue = ""
                adjustmentPending = false
                return
            }
            guard !moving else {
                if initial || preferenceChanged { settledValue = format(fraction) }
                return
            }
            // A completed seek behind a sheet must expose its value before focus
            // returns. Only defer feedback for an actively focused playhead.
            let focusedForUpdate = isAccessibilityFocused()
                && controlView?.window?.isKeyWindow == true
                && controlView?.window?.attachedSheet == nil
			if initial || preferenceChanged || !focusedForUpdate || !shouldAnnounce {
                settledValue = formatted ?? ""
                adjustmentPending = false
                return
            }
            let notifyWhenSettled = adjustmentPending || movementFinished || continuingNotification
            pendingValueShouldNotify = notifyWhenSettled
            adjustmentPending = false
            // Delay only the accessible value, never the native slider or seek action.
            // Retain the previous value during this delay and throughout jogging.
            pendingValue = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard let self else { return }
                    // A seek can still be finishing after its last clock update.
                    while self.isMoving() {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard !Task.isCancelled, self.feedback == .whenStopped else { return }
                    let value = self.format(self.doubleValue)
                    let valueChanged = self.settledValue != value
                    self.settledValue = value
                    self.pendingValue = nil
                    self.pendingValueShouldNotify = false
                    if notifyWhenSettled, valueChanged, focusedForUpdate,
                       self.announcesValueChanges(), self.isAccessibilityFocused(),
                       self.controlView?.window?.isKeyWindow == true, self.controlView?.window?.attachedSheet == nil {
                        ClipEntryDiagnostics.record("playhead.postValueChanged \(ClipEntryDiagnostics.identity(self))")
                        NSAccessibility.post(element: self, notification: .valueChanged)
                    }
                } catch { }
            }
        }

        override func accessibilityValue() -> Any? {
            // Do not consult the live playback state here: a query between
            // clock updates must see the same value as the previous query.
            settledValue
        }

        override func accessibilityValueDescription() -> String? {
            accessibilityValue() as? String
        }

        override func setAccessibilityValue(_ value: Any?) {
            beginAdjustment()
            super.setAccessibilityValue(value)
        }

        override func accessibilityPerformIncrement() -> Bool {
            (controlView as? PlayheadSlider)?.adjustFrame(forward: true) ?? false
        }

        override func accessibilityPerformDecrement() -> Bool {
            (controlView as? PlayheadSlider)?.adjustFrame(forward: false) ?? false
        }
    }
}

/// Temporary entry diagnostics. No focus setters or accessibility notifications are issued here.
@MainActor enum ClipEntryDiagnostics {
    private static let logger = Logger(subsystem: "com.marconius.trimato", category: "ClipEntryDiagnostics")
    static func record(_ message: @autoclosure () -> String) {
        #if DEBUG
        let entry = message()
        logger.notice("\(entry, privacy: .public)")
        #endif
    }
    static func identity(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return "\(type(of: object)):\(ObjectIdentifier(object))"
    }
    static func window(_ window: NSWindow?) -> String {
        guard let window else { return "window=nil" }
        return "window=\(window.windowNumber) key=\(window.isKeyWindow) sheet=\(window.attachedSheet != nil) responder=\(identity(window.firstResponder))"
    }
    static func snapshot(_ slider: NSSlider) {
        #if DEBUG
        func describe(_ object: NSObject, _ relation: String) {
            func read(_ key: String) -> Any? {
                object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
            }
            // Log presence rather than media names or time values.
            let role = read("accessibilityRole") as? String ?? "nil"
            let hasLabel = !(read("accessibilityLabel") as? String ?? "").isEmpty
            let hasValue = read("accessibilityValue") != nil
            record("element \(relation) \(identity(object)) role=\(role) labelPresent=\(hasLabel) valuePresent=\(hasValue)")
        }
        func walk(_ view: NSView, _ depth: Int) {
            guard depth < 5 else { return }
            describe(view, "view[\(depth)]")
            view.subviews.forEach { walk($0, depth + 1) }
        }
        walk(slider, 0)
        if let cell = slider.cell { describe(cell, "cell") }
        #endif
    }
}
