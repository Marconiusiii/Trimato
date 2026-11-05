import AppKit
import Testing
@testable import Trimato

@MainActor
struct UndoAnnouncementsTests {
    @Test func consecutiveGroupsReportTheCompletedNameAndQueueEachConfirmation() {
        let manager = UndoManager()
        manager.groupsByEvent = false
        let target = NSObject()
        var edits = [1, 2, 3]
        var messages: [String] = []
        let observer = UndoAnnouncements(manager: manager) { message in
            #expect(message.accessibilitySpeechAnnouncementPriority == .low)
            messages.append(String(message.characters))
        }
        defer { withExtendedLifetime(observer) {} }

        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: target) { _ in edits.removeLast() }
        manager.endUndoGrouping()
        manager.beginUndoGrouping()
        for _ in 0..<2 {
            manager.registerUndo(withTarget: target) { _ in edits.removeLast() }
        }
        manager.setActionName("Move Clips")
        manager.endUndoGrouping()

        manager.undo()
        #expect(edits == [1])
        #expect(messages == ["Undid Move Clips."])
        manager.undo()
        #expect(edits.isEmpty)
        manager.undo()
        #expect(messages == ["Undid Move Clips.", "Undone."])
    }

    @Test func typingUndoUsesTheTextEditorsOwnManager() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = NSTextView(frame: window.contentLayoutRect)
        editor.allowsUndo = true
        window.contentView = editor
        window.makeFirstResponder(editor)
        let manager = try #require(editor.undoManager)
        var messages: [String] = []
        let observer = UndoAnnouncements(manager: manager) { messages.append(String($0.characters)) }
        defer { withExtendedLifetime(observer) {} }
        editor.insertText("A line of text", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        try #require(manager.canUndo)
        let name = manager.undoActionName
        manager.undo()
        #expect(editor.string.isEmpty)
        #expect(messages == [name.isEmpty ? "Undone." : "Undid \(name)."])
    }
}
