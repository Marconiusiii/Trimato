import AppKit
import AVFoundation
import Testing
import SwiftUI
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
        #expect(labels.contains("Trim Silences…"))
        #expect(all.contains { label($0) == "Track Effects" && attribute($0, "accessibilityRole") as? String == "AXHeading" })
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
        let trim = try #require(labels.firstIndex(of: "Trim Silences…"))
        let effectsHeading = try #require(all.firstIndex {
            label($0) == "Track Effects" && attribute($0, "accessibilityRole") as? String == "AXHeading"
        })
        #expect(trim + 1 == effectsHeading)
        for name in ["Playback", "Markers", "Move and Edit"] {
            let group = try #require(all.firstIndex {
                label($0) == name && attribute($0, "accessibilityRole") as? String == "AXGroup"
            })
            #expect(group < trim)
            #expect(!elements(all[group]).contains { label($0) == "Trim Silences…" })
        }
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

    @Test func trackSilenceSheetFindsPreviewsAndAppliesAnUndoableEdit() async throws {
        let url = try AudioEditorRevisionTests().fixture(duration: 4) { t in
            t >= 1 && t < 3 ? 0 : Float(0.2 * sin(2 * .pi * 220 * t))
        }
        let asset = MediaAssetRecord(name: "Pause take", originalPath: url.path, duration: ProjectTime(seconds: 4),
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 4)))])
        var project = TrimatoProject(); project.media = [asset]
        _ = try project.append(asset: asset)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager(); undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let registry = TrackCuttingBoardWindowRegistry.shared
        let editor = registry.open(controller: controller, track: try #require(project.tracks.first))
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        let window = try #require(editor.window)
        for _ in 0..<500 {
            if editor.player.canControlPlayback { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let root = try #require(window.contentView)
        func find(_ name: String, _ view: NSView) -> NSObject? {
            elements(view).first { label($0) == name }
        }
        func enabled(_ control: NSObject) -> Bool {
            if let cell = control as? NSButtonCell { return cell.isEnabled }
            if let control = control as? NSControl { return control.isEnabled }
            return ((attribute(control, "isAccessibilityEnabled") as? Bool) ?? (attribute(control, "accessibilityEnabled") as? Bool)) == true
        }
        func press(_ control: NSObject) throws {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            try #require(control.responds(to: selector))
            let action = unsafeBitCast(control.method(for: selector), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            try #require(action(control, selector))
        }
        try press(try #require(find("Trim Silences…", root)))
        for _ in 0..<100 {
            if window.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let sheet = try #require(window.attachedSheet)
        let setupContent = try #require(sheet.contentView)
        setupContent.layoutSubtreeIfNeeded()
        for _ in 0..<100 {
            if find("Find Pauses", setupContent) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(elements(setupContent).contains { attribute($0, "accessibilityRole") as? String == "AXPopUpButton" },
            "Sheet hierarchy: \(elements(setupContent).map { "\(attribute($0, "accessibilityRole") ?? "no role"): \(label($0))" }.joined(separator: "; "))")
        #expect(find("Trim Pauses", setupContent) == nil)
        #expect(find("Detected Pauses", setupContent) == nil)
        try press(try #require(find("Find Pauses", setupContent)))
        for _ in 0..<1000 {
            if sheet.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let results = try #require(sheet.attachedSheet)
        let content = try #require(results.contentView)
        for _ in 0..<100 {
            if find("Prepare Trimmed Preview", content) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(find("Review 1 Pause", content) != nil)
        #expect(find("Find Pauses", content) == nil)
        #expect(find("Play Selected Pause", content) == nil)
        #expect(find("Back to Settings", content) != nil)
        #expect(!enabled(try #require(find("Trim Pauses", content))))
        let table = try #require(elements(content).first {
            label($0) == "Detected Pauses" && ["AXTable", "AXOutline"].contains(attribute($0, "accessibilityRole") as? String ?? "")
        })
        #expect(!elements(table).contains { label($0) == "Trim Pauses" })
        #expect(controller.project == project)
        try press(try #require(find("Prepare Trimmed Preview", content)))
        for _ in 0..<1500 {
            if let apply = find("Trim Pauses", content), enabled(apply) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(enabled(try #require(find("Trim Pauses", content))))
        let apply = try #require(find("Trim Pauses", content))
        try #require(enabled(apply))
        #expect(controller.project == project)
        undo.beginUndoGrouping()
        try press(apply)
        undo.endUndoGrouping()
        for _ in 0..<100 {
            if window.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(window.attachedSheet == nil)
        #expect(controller.project.duration < project.duration)
        undo.undo()
        #expect(controller.project == project)
    }

    @Test(arguments: [false, true])
    func emptyAndFailedSearchesPresentSeparateResults(missingMedia: Bool) async throws {
        let (controller, track, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        if missingMedia { controller.document.project.media[0].originalPath = "/tmp/missing-pause-fixture-\(UUID()).wav" }
        let baseline = controller.project
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 450),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TrackTrimSilencesView(controller: controller,
            trackID: track.id, markedRange: nil, applied: { _ in Issue.record("Unexpected edit") }))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let content = try #require(window.contentView)
        for _ in 0..<100 {
            if elements(content).contains(where: { label($0) == "Find Pauses" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let button = try #require(elements(content).first { label($0) == "Find Pauses" })
        let selector = NSSelectorFromString("accessibilityPerformPress")
        try #require(button.responds(to: selector))
        let press = unsafeBitCast(button.method(for: selector), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
        try #require(press(button, selector))
        for _ in 0..<1000 {
            if window.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = try #require(window.attachedSheet?.contentView)
        for _ in 0..<100 {
            if elements(result).contains(where: { attribute($0, "accessibilityRole") as? String == "AXHeading" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let names = elements(result).map(label)
        #expect(names.contains(missingMedia ? "Could Not Find Pauses" : "No Pauses Found"))
        #expect(!names.contains("Detected Pauses"))
        #expect(!names.contains("Trim Pauses"))
        #expect(controller.project == baseline)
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
