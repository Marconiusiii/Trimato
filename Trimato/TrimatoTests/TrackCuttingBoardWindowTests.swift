import AppKit
import AVFoundation
import Testing
@testable import Trimato

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct TrackCuttingBoardWindowTests {
    private func fixture() throws -> (ProjectController, TimelineTrack, URL) {
        let url = try AudioEditorRevisionTests().fixture(duration: 2) { Float(0.03 * sin(2 * .pi * 180 * $0)) }
        let asset = MediaAssetRecord(name: "Track take", originalPath: url.path, duration: ProjectTime(seconds: 2),
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2)))])
        var project = TrimatoProject()
        project.media = [asset]
        _ = try project.append(asset: asset)
        return (ProjectController(document: ProjectDocument(project: project)), try #require(project.tracks.first), url)
    }

    private func attribute(_ item: NSObject, _ key: String) -> Any? {
        item.responds(to: NSSelectorFromString(key)) ? item.value(forKey: key) : nil
    }
    private func elements(_ item: NSObject) -> [NSObject] {
        [item] + ((attribute(item, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(elements)
    }
    private func label(_ item: NSObject) -> String {
        (attribute(item, "accessibilityLabel") as? String) ?? (attribute(item, "accessibilityTitle") as? String) ?? ""
    }

    @Test func openedTrackWindowExposesSeparateControls() async throws {
        let (controller, track, url) = try fixture()
        let registry = TrackCuttingBoardWindowRegistry.shared
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        let editor = registry.open(controller: controller, track: track)
        let window = try #require(editor.window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<500 {
            if editor.player.canControlPlayback { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(editor.player.canControlPlayback, "Track preview did not become ready: \(editor.player.errorMessage ?? "no reported error")")
        #expect(window.sheetParent == nil)
        #expect(registry.open(controller: controller, track: track) === editor)
        window.contentView?.layoutSubtreeIfNeeded()
        let root = try #require(window.contentView)
        let all = elements(root)
        let labels = all.map(label)
        #expect(!all.contains { attribute($0, "accessibilityRole") as? String == "AXTabGroup" })
        for removed in ["Reapply Selected Effect", "Reapply All Effects", "Apply Track Effects", "Cancel"] {
            #expect(!labels.contains(removed))
        }
        let table = try #require(all.first { ["AXTable", "AXOutline"].contains(attribute($0, "accessibilityRole") as? String ?? "") },
            "Native hierarchy: \(all.map { "\(attribute($0, "accessibilityRole") ?? "no role"): \(label($0))" }.joined(separator: "; "))")
        #expect(label(table) == "Track Effects")
        let playhead = try #require(labels.firstIndex(of: "Track playhead"))
        let effects = try #require(all.firstIndex { $0 === table })
        #expect(playhead < effects)
        for (name, controls) in [
            ("Markers", ["Mark In", "Clear In", "Mark Out", "Clear Out"]),
            ("Playback", ["Play", "Step backward one frame", "Step forward one frame", "Play In–Out Range"]),
            ("Move and Edit", ["Go to start", "Previous edit point", "Next edit point", "Go to end"])
        ] {
            let group = try #require(all.first { label($0) == name && attribute($0, "accessibilityRole") as? String == "AXGroup" })
            let children = elements(group)
            for control in controls { #expect(children.contains { label($0) == control }) }
            #expect(!children.contains { $0 === table })
            #expect(!children.contains { label($0) == "Track playhead" })
        }

    }

    @Test func openedTrackWindowDispatchesPlaybackKeysAndProtectsTextAndSheets() async throws {
        let (controller, track, url) = try fixture()
        let registry = TrackCuttingBoardWindowRegistry.shared
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        let editor = registry.open(controller: controller, track: track)
        let window = try #require(editor.window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<500 {
            if window.isKeyWindow && editor.player.canControlPlayback { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(editor.player.canControlPlayback)
        let root = try #require(window.contentView)
        try #require(window.isKeyWindow, "macOS did not allow the Track Cutting Board test window to become key; keyboard dispatch is unverified.")
        #expect(registry.activePlayer === editor.player)
        func key(_ text: String, _ code: UInt16) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
        }
        try key("l", 37)
        #expect(editor.player.player.rate > 0)
        try key("k", 40)
        #expect(editor.player.player.rate == 0)
        try key("j", 38)
        #expect(editor.player.player.rate < 0)
        try key("k", 40)
        #expect(editor.player.player.rate == 0)
        try key(" ", 49)
        #expect(editor.player.player.rate > 0)
        try key(" ", 49)
        #expect(editor.player.player.rate == 0)
        try key("i", 34)
        try key("o", 31)
        #expect(editor.player.inMarker != nil && editor.player.outMarker != nil)

        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        root.addSubview(text)
        window.makeFirstResponder(text)
        try key("l", 37)
        #expect(text.string == "l")
        #expect(editor.player.player.rate == 0)
        text.removeFromSuperview()

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet, completionHandler: nil)
        #expect(!editor.acceptsKeyboardCommands)
        #expect(registry.activePlayer == nil)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: sheet.windowNumber, context: nil, characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37))
        #expect(editor.player.handleEditorKeyEvent(event) === event)
        window.endSheet(sheet)
        sheet.orderOut(nil)
    }

    @Test func confirmedEffectsCommitImmediatelyAndOpenWindowRefreshesAfterUndo() async throws {
        let (controller, track, url) = try fixture()
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let registry = TrackCuttingBoardWindowRegistry.shared
        let editor = registry.open(controller: controller, track: track)
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        var filter = ClipFilter(kind: .tone)
        filter.values["low"] = 6
        undo.beginUndoGrouping()
        try editor.session.commit(filter)
        undo.endUndoGrouping()
        #expect(controller.project.track(id: track.id)?.clips.first?.filters.first?.value("low") == 6)
        #expect(editor.session.filters == [filter])
        #expect(!editor.session.hasChanges)
        #expect(editor.window?.undoManager === undo)
        undo.undo()
        for _ in 0..<100 where !editor.session.filters.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(editor.session.filters.isEmpty)
        undo.redo()
        for _ in 0..<100 where editor.session.filters.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(editor.session.filters == [filter])
        undo.beginUndoGrouping()
        try editor.session.commitRemoval(filter)
        undo.endUndoGrouping()
        #expect(controller.project.track(id: track.id)?.effectDefaults.isEmpty == true)
        #expect(controller.project.track(id: track.id)?.clips.first?.filters.isEmpty == true)
    }
}
