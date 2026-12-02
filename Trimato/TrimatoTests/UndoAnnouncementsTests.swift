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
			#expect(message.accessibilitySpeechAnnouncementPriority == .high)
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

	@Test func consecutiveUndoAndRedoReportCompletedEditsInOrder() throws {
		let controller = ProjectController(document: ProjectDocument())
		let manager = UndoManager()
		manager.groupsByEvent = false
		controller.installUndoManager(manager)
		var messages: [String] = []
		let observer = UndoAnnouncements(manager: manager) { message in
			#expect(message.accessibilitySpeechAnnouncementPriority == .high)
			messages.append(String(message.characters))
		}
		defer { withExtendedLifetime(observer) {} }

		manager.beginUndoGrouping()
		controller.createFolder(named: "One")
		manager.endUndoGrouping()
		let folder = try #require(controller.project.folders.first)
		manager.beginUndoGrouping()
		controller.renameFolder(folder.id, to: "Two")
		manager.endUndoGrouping()
		manager.undo()
		manager.undo()
		manager.redo()
		manager.redo()
		manager.redo()
		#expect(messages == ["Undid Rename Project Folder.", "Undid Create Project Folder.",
			"Redid Create Project Folder.", "Redid Rename Project Folder."])
		#expect(controller.project.folders.map(\.name) == ["Two"])
	}

	@Test func nativeEditActionsUseTheWindowUndoManagerFromThePlayhead() throws {
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
			styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		defer { window.close() }
		let playhead = NativePlayheadSlider.PlayheadSlider(frame: window.contentLayoutRect)
		playhead.cell = NativePlayheadSlider.PlayheadCell()
		window.contentView = playhead
		try #require(window.makeFirstResponder(playhead))
		let manager = try #require(window.undoManager)
		try #require(playhead.undoManager === manager)
		manager.groupsByEvent = false
		let controller = ProjectController(document: ProjectDocument())
		controller.installUndoManager(manager)
		var messages: [String] = []
		let observer = UndoAnnouncements(manager: manager) { message in
			#expect(message.accessibilitySpeechAnnouncementPriority == .high)
			messages.append(String(message.characters))
		}
		defer { withExtendedLifetime(observer) {} }

		manager.beginUndoGrouping()
		controller.createFolder(named: "Media")
		manager.endUndoGrouping()
		let undo = NSMenuItem(title: manager.undoMenuItemTitle, action: Selector(("undo:")), keyEquivalent: "z")
		try #require(playhead.tryToPerform(try #require(undo.action), with: undo))
		#expect(controller.project.folders.isEmpty)
		#expect(messages == ["Undid Create Project Folder."])

		let redo = NSMenuItem(title: manager.redoMenuItemTitle, action: Selector(("redo:")), keyEquivalent: "Z")
		try #require(playhead.tryToPerform(try #require(redo.action), with: redo))
		#expect(controller.project.folders.map(\.name) == ["Media"])
		#expect(messages == ["Undid Create Project Folder.", "Redid Create Project Folder."])
		#expect(window.firstResponder === playhead)
		#expect(!window.isVisible && !window.isKeyWindow)
	}

	@Test func projectFeedbackWaitsOnlyForPlaybackChanges() {
		let manager = UndoManager()
		manager.groupsByEvent = false
		let target = NSObject()
		let empty = TrimatoProject()
		var project = empty
		var messages: [String] = []
		var afterPlayheadUpdate: [() -> Void] = []
		let observer = UndoAnnouncements(manager: manager) { message in
			#expect(message.accessibilitySpeechAnnouncementPriority == .high)
			messages.append(String(message.characters))
		}
		observer.registerProjectFeedback(for: manager, snapshot: { project }) { confirmation in
			afterPlayheadUpdate.append(confirmation)
			return true
		}
		defer { withExtendedLifetime(observer) {} }

		project.name = "Renamed"
		manager.beginUndoGrouping()
		manager.registerUndo(withTarget: target) { _ in project = empty }
		manager.setActionName("Rename Project")
		manager.endUndoGrouping()
		manager.undo()
		#expect(messages == ["Undid Rename Project."])
		#expect(afterPlayheadUpdate.isEmpty)

		project.tracks.append(TimelineTrack(name: "Video", kind: .video, clips: []))
		let edited = project
		manager.beginUndoGrouping()
		manager.registerUndo(withTarget: target) { target in
			project = empty
			manager.registerUndo(withTarget: target) { _ in project = edited }
			manager.setActionName("Add Track")
		}
		manager.setActionName("Add Track")
		manager.endUndoGrouping()
		manager.undo()
		manager.redo()
		#expect(messages == ["Undid Rename Project."])
		#expect(afterPlayheadUpdate.count == 2)
		for confirmation in afterPlayheadUpdate { confirmation() }
		#expect(messages == ["Undid Rename Project.", "Undid Add Track.", "Redid Add Track."])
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
