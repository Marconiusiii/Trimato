import Accessibility
import AppKit

/// Capture each action name before its undo manager changes the stacks.
@MainActor
final class UndoAnnouncements: NSObject {
    static let shared = UndoAnnouncements { message in
		let text = String(message.characters)
		DispatchQueue.main.async {
			guard !AudioCaptureSession.suppressesAnnouncements, let app = NSApp else { return }
			NSAccessibility.post(element: (app.keyWindow as Any?) ?? app,
				notification: .announcementRequested,
				userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
			ClipEntryDiagnostics.record("undo.announcementPosted \(ClipEntryDiagnostics.window(app.keyWindow))")
		}
    }

    private let announce: (AttributedString) -> Void
    private var pending: [ObjectIdentifier: String] = [:]

    init(manager: UndoManager? = nil, announce: @escaping (AttributedString) -> Void) {
        self.announce = announce
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willUndo(_:)), name: .NSUndoManagerWillUndoChange, object: manager)
        center.addObserver(self, selector: #selector(didUndo(_:)), name: .NSUndoManagerDidUndoChange, object: manager)
		center.addObserver(self, selector: #selector(willRedo(_:)), name: .NSUndoManagerWillRedoChange, object: manager)
		center.addObserver(self, selector: #selector(didRedo(_:)), name: .NSUndoManagerDidRedoChange, object: manager)
    }

    func skipConfirmation(for manager: UndoManager?) {
		guard let manager, manager.isUndoing || manager.isRedoing else { return }
        pending.removeValue(forKey: ObjectIdentifier(manager))
    }

    @objc private nonisolated func willUndo(_ notification: Notification) {
		capture(notification, isRedo: false)
	}

	@objc private nonisolated func willRedo(_ notification: Notification) {
		capture(notification, isRedo: true)
	}

	private nonisolated func capture(_ notification: Notification, isRedo: Bool) {
        guard Thread.isMainThread, let manager = notification.object as? UndoManager else { return }
        MainActor.assumeIsolated {
			let name = isRedo ? manager.redoActionName : manager.undoActionName
			let text = if name == "Delete Freeze Frame" {
				isRedo ? manager.redoMenuItemTitle : manager.undoMenuItemTitle
			} else if name.isEmpty {
				isRedo ? "Redone." : "Undone."
			} else {
				isRedo ? "Redid \(name)." : "Undid \(name)."
			}
			pending[ObjectIdentifier(manager)] = text
        }
    }

    @objc private nonisolated func didUndo(_ notification: Notification) {
		complete(notification)
	}

	@objc private nonisolated func didRedo(_ notification: Notification) {
		complete(notification)
	}

	private nonisolated func complete(_ notification: Notification) {
        guard Thread.isMainThread, let manager = notification.object as? UndoManager else { return }
        MainActor.assumeIsolated {
			let command = notification.name == .NSUndoManagerDidRedoChange ? "redo" : "undo"
			ClipEntryDiagnostics.record("undo.completed command=\(command) \(ClipEntryDiagnostics.window(NSApp?.keyWindow))")
			guard let text = pending.removeValue(forKey: ObjectIdentifier(manager)) else { return }
			var message = AttributedString(text)
			message.accessibilitySpeechAnnouncementPriority = .high
            announce(message)
        }
    }
}
