import Accessibility
import AppKit

/// Capture the action name while it is still at the top of its manager's Undo stack.
@MainActor
final class UndoAnnouncements: NSObject {
    static let shared = UndoAnnouncements { message in
        guard !AudioCaptureSession.suppressesAnnouncements else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    private let announce: (AttributedString) -> Void
    private var pending: [ObjectIdentifier: String] = [:]

    init(manager: UndoManager? = nil, announce: @escaping (AttributedString) -> Void) {
        self.announce = announce
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willUndo(_:)), name: .NSUndoManagerWillUndoChange, object: manager)
        center.addObserver(self, selector: #selector(didUndo(_:)), name: .NSUndoManagerDidUndoChange, object: manager)
    }

    func skipConfirmation(for manager: UndoManager?) {
        guard let manager, manager.isUndoing else { return }
        pending.removeValue(forKey: ObjectIdentifier(manager))
    }

    @objc private nonisolated func willUndo(_ notification: Notification) {
        guard Thread.isMainThread, let manager = notification.object as? UndoManager else { return }
        MainActor.assumeIsolated {
            pending[ObjectIdentifier(manager)] = manager.undoActionName
        }
    }

    @objc private nonisolated func didUndo(_ notification: Notification) {
        guard Thread.isMainThread, let manager = notification.object as? UndoManager else { return }
        MainActor.assumeIsolated {
            guard let name = pending.removeValue(forKey: ObjectIdentifier(manager)) else { return }
            var message = AttributedString(name.isEmpty ? "Undone." : "Undid \(name).")
            message.accessibilitySpeechAnnouncementPriority = .low
            announce(message)
        }
    }
}
