import Accessibility
import AppKit

/// Capture each action name before its undo manager changes the stacks.
@MainActor
final class UndoAnnouncements: NSObject {
    static let shared = UndoAnnouncements { message in
		guard !AudioCaptureSession.suppressesAnnouncements, let app = NSApp else { return }
		NSAccessibility.post(element: (app.keyWindow as Any?) ?? app,
			notification: .announcementRequested,
			userInfo: [.announcement: String(message.characters), .priority: NSAccessibilityPriorityLevel.medium.rawValue])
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
			pending[ObjectIdentifier(manager)] = isRedo ? manager.redoActionName : manager.undoActionName
        }
    }

    @objc private nonisolated func didUndo(_ notification: Notification) {
		complete(notification, verb: "Undid", fallback: "Undone.")
	}

	@objc private nonisolated func didRedo(_ notification: Notification) {
		complete(notification, verb: "Redid", fallback: "Redone.")
	}

	private nonisolated func complete(_ notification: Notification, verb: String, fallback: String) {
        guard Thread.isMainThread, let manager = notification.object as? UndoManager else { return }
        MainActor.assumeIsolated {
            guard let name = pending.removeValue(forKey: ObjectIdentifier(manager)) else { return }
			var message = AttributedString(name.isEmpty ? fallback : "\(verb) \(name).")
			message.accessibilitySpeechAnnouncementPriority = .default
            announce(message)
        }
    }
}
