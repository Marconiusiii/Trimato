import AppKit
import SwiftUI
import QuartzCore
@testable import Trimato

/// Exercises real SwiftUI layout without showing a window or changing focus.
@main struct MixerLayoutCheck {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var project = TrimatoProject(name: "Hidden Mixer layout check")
        project.tracks = [TimelineTrack(name: "Audio", kind: .audio, clips: [])]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let player = ProjectPlayerViewModel()
        player.player.isMuted = true
        let session = MixerSession(controller: controller, player: player)
        let host = NSHostingController(rootView: MixerView(session: session, player: player))
        if CommandLine.arguments.contains("--bounded") { host.sizingOptions = [] }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.contentMinSize = NSSize(width: 440, height: 540)
        host.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))
        var times: [Double] = []
        for tick in 0..<80 {
            let start = CACurrentMediaTime()
            player.playbackClock.update(ProjectTime(seconds: Double(tick) / 10), frameRate: 30)
            session.change(\.pan, to: Double(tick % 41 - 20) / 100)
            // Drain SwiftUI's scheduled transactions, then force actual host layout.
            try? await Task.sleep(for: .milliseconds(1))
            host.view.layoutSubtreeIfNeeded()
            times.append((CACurrentMediaTime() - start) * 1000)
            precondition(!window.isVisible && !window.isKeyWindow && !app.isActive)
        }
        let sorted = times.sorted()
        print(String(format: "Mixer layout: median %.2f ms; p95 %.2f ms; max %.2f ms", sorted[40], sorted[76], sorted.last!))
        for size in [NSSize(width: 440, height: 540), NSSize(width: 900, height: 1000), NSSize(width: 500, height: 800)] {
            window.setContentSize(size)
            host.view.layoutSubtreeIfNeeded()
            precondition(abs(host.view.frame.width - size.width) < 1)
            precondition(abs(host.view.frame.height - size.height) < 1)
            precondition(!window.isVisible && !window.isKeyWindow)
        }
        print("PASS: Mixer host follows small, large and restored viewport sizes without showing a window")
        // The actual shared slider must expose its native label, value and actions.
        var pan = 0.0
		let sliderHost = NSHostingController(rootView: AudioValueSlider(label: "Pan", value: Binding(get: { pan }, set: { pan = $0 }), range: -1...1, step: 0.01, unit: "", identifier: "layout.check.pan", percentRatio: true, spokenValue: MixerValue.position).environment(\.accessibilityEnabled, true))
        window.contentViewController = sliderHost
        sliderHost.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))
        var seen = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            if object.responds(to: NSSelectorFromString("accessibilityRole")), object.value(forKey: "accessibilityRole") as? String == "AXSlider" { return object }
            if object.responds(to: NSSelectorFromString("accessibilityChildren")), let children = object.value(forKey: "accessibilityChildren") as? [NSObject] {
                for child in children { if let found = find(child) { return found } }
            }
            return nil
        }
		guard let slider = find(sliderHost.view) else { fatalError("Mixer Pan slider missing from accessibility hierarchy") }
		let title = slider.value(forKey: "accessibilityTitleUIElement") as? NSObject
		let label = title?.value(forKey: "accessibilityValue") as? String
		precondition(label == "Pan", "Missing linked Pan label")
		precondition(slider.value(forKey: "accessibilityValueDescription") as? String == "Center")
		precondition(slider.responds(to: NSSelectorFromString("accessibilityPerformIncrement")))
		precondition(slider.responds(to: NSSelectorFromString("accessibilityPerformDecrement")))
		_ = (slider as AnyObject).accessibilityPerformIncrement()
		precondition(abs(pan - 0.01) < 0.00001, "Increment precision changed")
		_ = (slider as AnyObject).accessibilityPerformDecrement()
		precondition(abs(pan) < 0.00001, "Decrement did not restore center")
        precondition(!window.isVisible && !app.isActive)
        print("PASS: native Pan label, slider role, increment/decrement precision; no window shown or activated")
		func sliders(_ view: NSView) -> [NumericValueSlider] {
			if let slider = view as? NumericValueSlider { return [slider] }
			return view.subviews.flatMap(sliders)
		}
		let panSliders = sliders(sliderHost.view)
		precondition(panSliders.count == 1)
		let knob = panSliders[0]
		precondition(window.makeFirstResponder(knob) && window.firstResponder === knob)
		func key(_ code: UInt16, _ characters: String, shift: Bool = false) async {
			let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
				timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
				characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
			window.sendEvent(event)
			try? await Task.sleep(for: .milliseconds(20))
		}
		await key(126, "\u{F700}", shift: true)
		precondition(pan == 0.10)
		await key(36, "\r")
		guard let input = window.firstResponder as? NSTextView else { fatalError("Pan did not enter exact editing") }
		input.insertText("-25%", replacementRange: input.selectedRange())
		await key(36, "\r")
		precondition(window.firstResponder === knob && pan == -0.25 && knob.displayValue == "-25%")
		await key(36, "\r")
		guard let cancel = window.firstResponder as? NSTextView else { fatalError("Pan could not reopen") }
		cancel.insertText("45", replacementRange: cancel.selectedRange())
		await key(53, "\u{1b}")
		precondition(window.firstResponder === knob && pan == -0.25)
		await key(36, "\r")
		guard let precise = window.firstResponder as? NSTextView else { fatalError("Fractional Pan entry missing") }
		precise.insertText("-0.25%", replacementRange: precise.selectedRange())
		await key(36, "\r")
		precondition(pan == -0.0025)
		precondition(slider.value(forKey: "accessibilityValueDescription") as? String == "0.25 percent left")
		print("PASS: signed pan, Shift-Arrow, Return and Escape")
		var filter = ClipFilter(kind: .tone)
		filter.highPassEnabled = true
		filter.lowPassEnabled = true
		var applied = false
		let effectHost = NSHostingController(rootView: VStack {
			ClipFilterParameters(filter: Binding(get: { filter }, set: { filter = $0 }))
			NativeDefaultButton(title: "Apply") { applied = true }
		}.environment(\.accessibilityEnabled, true))
		window.contentViewController = effectHost
		window.setContentSize(NSSize(width: 580, height: 400))
		effectHost.view.layoutSubtreeIfNeeded()
		try? await Task.sleep(for: .milliseconds(50))
		let controls = sliders(effectHost.view)
		precondition(controls.count == 5)
		for (index, id) in ["highpass", "lowpass"].enumerated() {
			let cutoff = controls[index + 3]
			precondition(window.makeFirstResponder(cutoff) && window.firstResponder === cutoff)
			let original = filter.value(id)
			await key(126, "\u{F700}")
			precondition(filter.value(id) == original + 1)
			await key(125, "\u{F701}", shift: true)
			precondition(filter.value(id) == original - 9)
			await key(36, "\r")
			guard let editor = window.firstResponder as? NSTextView else { fatalError("Return activated default button instead of \(id)") }
			let value = index == 0 ? 122 : 16543
			editor.insertText("\(value) Hz", replacementRange: editor.selectedRange())
			await key(36, "\r")
			precondition(!applied && filter.value(id) == Double(value) && window.firstResponder === cutoff)
		}
		print("PASS: one Hz steps, typed cutoff values, default action remains idle")
		var duration = "1.0"
		var dismissed = false
		let durationHost = NSHostingController(rootView: VStack {
			TransitionDurationField(text: Binding(get: { duration }, set: { duration = $0 }), minimum: 0.01)
			Button("Cancel") { dismissed = true }.keyboardShortcut(.cancelAction)
			Button("Add Freeze Frame") { applied = true }.keyboardShortcut(.defaultAction)
		})
		window.contentViewController = durationHost
		durationHost.view.layoutSubtreeIfNeeded()
		try? await Task.sleep(for: .milliseconds(50))
		guard let time = sliders(durationHost.view).first else { fatalError("Duration missing") }
		precondition(window.makeFirstResponder(time))
		for cancelEdit in [true, false] {
			await key(36, "\r")
			guard let field = window.firstResponder as? NSTextView else { fatalError("Duration editor missing") }
			field.insertText("2.375", replacementRange: field.selectedRange())
			if cancelEdit { await key(53, "\u{1b}") } else { await key(36, "\r") }
			precondition(!applied && !dismissed && window.firstResponder === time)
			precondition(duration == (cancelEdit ? "1.0" : "2.375"))
		}
		print("PASS: duration commit and cancellation leave the window actions idle")
		session.close()
        window.close()
    }
}
