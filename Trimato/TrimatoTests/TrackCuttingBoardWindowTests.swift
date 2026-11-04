import AppKit
import Combine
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
        if item.responds(to: NSSelectorFromString(key)) { return item.value(forKey: key) }
        // AppKit table/list row proxies expose the attribute API rather than these selectors.
        let attributes: [String: NSAccessibility.Attribute] = [
            "accessibilityChildren": .children, "accessibilityRole": .role,
            "accessibilityLabel": .description, "accessibilityTitle": .title
        ]
        guard let attribute = attributes[key] else { return nil }
        return item.accessibilityAttributeValue(attribute)
    }
    private func elements(_ item: NSObject) -> [NSObject] {
        [item] + ((attribute(item, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(elements)
    }
    private func label(_ item: NSObject) -> String {
        (attribute(item, "accessibilityLabel") as? String) ?? (attribute(item, "accessibilityTitle") as? String) ?? (attribute(item, "accessibilityValue") as? String) ?? ""
    }

    private func press(_ labelText: String, in view: NSObject) throws {
        let control = try #require(elements(view).first { label($0) == labelText })
        let selector = NSSelectorFromString("accessibilityPerformPress")
        try #require(control.responds(to: selector))
        let action = unsafeBitCast(control.method(for: selector), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
        try #require(action(control, selector))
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
        #expect(labels.contains("Add Effect…"))
        #expect(!labels.contains("Edit Effect…"))
        #expect(!labels.contains("Remove Effect"))
        let playhead = try #require(labels.firstIndex(of: "Track playhead"))
        let effects = try #require(labels.firstIndex(of: "Track Effects"))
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
            #expect(!children.contains { label($0) == "Track Effects" })
            #expect(!children.contains { label($0) == "Track playhead" })
        }

    }

    @Test func focusedEffectKeepsDeleteOutOfPlaybackRouting() throws {
        let player = ProjectPlayerViewModel()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        player.scopeCuttingBoardKeyboardCommands(to: window)
        player.cuttingBoardEffectControlFocused = true
        player.scopeKeyboardCommands(to: { true })
        var removedMarker = false
        player.deleteMarkerAtPlayhead = { removedMarker = true; return true }
        for key: UInt16 in [51, 117] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: key))
            #expect(player.handleEditorKeyEvent(event) === event)
        }
        #expect(!removedMarker)
    }

    @Test func addingEffectPublishesAfterItsSheetCloses() async throws {
        let (controller, track, url) = try fixture()
        let registry = TrackCuttingBoardWindowRegistry.shared
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        let editor = registry.open(controller: controller, track: track)
        let window = try #require(editor.window)
        let root = try #require(window.contentView)
        try press("Add Effect…", in: root)
        for _ in 0..<100 where window.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sheet = try #require(window.attachedSheet)
        let content = try #require(sheet.contentView)
        var sheetOpenAtAddition: Bool?
        let observer = editor.session.$filters.sink { filters in
            if filters.count == 1 { sheetOpenAtAddition = window.attachedSheet === sheet }
        }
        defer { observer.cancel() }
        let addCell = try #require(elements(content).first { label($0) == "Add" } as? NSButtonCell)
        let addButton = try #require(addCell.controlView as? NSButton)
        _ = addButton.accessibilityPerformPress()
        for _ in 0..<100 where sheetOpenAtAddition == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sheetOpenAtAddition == false)
        #expect(controller.project.track(id: track.id)?.effectDefaults.count == 1)
    }

    @Test func effectButtonsExposeActionsAndConfirmRemoval() async throws {
        let (controller, track, url) = try fixture()
        let filter = ClipFilter(kind: .tone)
        let other = ClipFilter(kind: .backgroundNoise)
        try controller.applyTrackEffects(trackID: track.id, filters: [other, filter], applying: [other.kind, filter.kind], expectedProject: controller.project)
        let registry = TrackCuttingBoardWindowRegistry.shared
        defer { registry.close(for: controller); try? FileManager.default.removeItem(at: url) }
        let editor = registry.open(controller: controller, track: try #require(controller.project.track(id: track.id)))
        let window = try #require(editor.window)
        window.makeKeyAndOrderFront(nil)
        let root = try #require(window.contentView)
        for _ in 0..<200 {
            if elements(root).contains(where: { label($0) == "\(filter.kind.title), Enabled" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let all = elements(root)
        let collection = try #require(all.first { label($0) == "Effects" })
        let items = try #require(attribute(collection, "accessibilityChildren") as? [NSObject])
        let button = try #require(items.first { label($0) == "\(filter.kind.title), Enabled" },
            "The effect button must be directly reachable from the collection.")
        #expect(attribute(button, "accessibilityRole") as? String == "AXButton")
        let actions = try #require(attribute(button, "accessibilityCustomActions") as? [NSAccessibilityCustomAction])
        #expect(actions.map(\.name).sorted() == ["Disable", "Remove…"])
        #expect(!button.accessibilityActionNames().contains(.showAlternateUI))
        let disable = try #require(actions.first { $0.name == "Disable" }?.handler)
        #expect(disable())
        for _ in 0..<100 {
            if elements(collection).contains(where: { label($0) == "\(filter.kind.title), Disabled" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let disabled = try #require((attribute(collection, "accessibilityChildren") as? [NSObject])?.first {
            label($0) == "\(filter.kind.title), Disabled"
        })
        let disabledActions = try #require(attribute(disabled, "accessibilityCustomActions") as? [NSAccessibilityCustomAction])
        #expect(disabledActions.map(\.name).sorted() == ["Enable", "Remove…"])
        #expect(controller.project.track(id: track.id)?.effectDefaults.first(where: { $0.id == other.id }) == other)
        try press("\(filter.kind.title), Disabled", in: collection)
        for _ in 0..<100 {
            if window.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let settings = try #require(window.attachedSheet)
        let settingsContent = try #require(settings.contentView)
        #expect(elements(settingsContent).contains { label($0) == "Enable Effect" })
        #expect(elements(settingsContent).contains {
            label($0) == filter.kind.title && attribute($0, "accessibilityRole") as? String == "AXHeading"
        })
        try press("Remove…", in: settingsContent)
        for _ in 0..<100 {
            if settings.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let nestedConfirmation = try #require(settings.attachedSheet?.contentView)
        try press("Cancel", in: nestedConfirmation)
        for _ in 0..<100 {
            if settings.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.project.track(id: track.id)?.effectDefaults.count == 2)
        try press("Cancel", in: settingsContent)
        for _ in 0..<100 {
            if window.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.project.track(id: track.id)?.effectDefaults.count == 2)
        let removeAction = try #require(disabledActions.first { $0.name == "Remove…" })
        let performRemoval = try #require(removeAction.handler)
        #expect(performRemoval())
        for _ in 0..<100 {
            if window.attachedSheet != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try press("Remove", in: try #require(window.attachedSheet?.contentView))
        for _ in 0..<100 {
            if window.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.project.track(id: track.id)?.effectDefaults == [other])
        #expect(elements(root).contains { label($0) == "Add Effect…" })
    }

    @Test(arguments: [false, true])
    func trackSilenceSheetAppliesAnUndoableEdit(generatePreview: Bool) async throws {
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
            if find("Generate Trim Preview", content) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(find("Review 1 Pause", content) != nil)
        #expect(find("Find Pauses", content) == nil)
        #expect(find("Play Selected Pause", content) == nil)
        #expect(find("Cancel", content) != nil)
        #expect(enabled(try #require(find("Trim Pauses", content))))
        let table = try #require(elements(content).first {
            label($0) == "Detected Pauses" && ["AXTable", "AXOutline"].contains(attribute($0, "accessibilityRole") as? String ?? "")
        })
        #expect(!elements(table).contains { label($0) == "Trim Pauses" })
        #expect(controller.project == project)
        #expect(find("Trim preview playhead", content) == nil)
        if generatePreview {
            try press(try #require(find("Generate Trim Preview", content)))
            for _ in 0..<1500 {
                if find("Trim preview playhead", content) != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(enabled(try #require(find("Trim Pauses", content))))
            #expect(find("Trim preview playhead", content) != nil)
            #expect(find("Generate Trim Preview", content) == nil)
            #expect(find("Go to Start", content) == nil)
            #expect(find("Play Preview", content) == nil)
        }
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
    func clipReviewTrimsWithOrWithoutPreview(generate: Bool) async throws {
        let url = try AudioEditorRevisionTests().fixture(duration: 4) { t in
            t >= 1 && t < 3 ? 0 : Float(0.2 * sin(2 * .pi * 220 * t))
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let model = VideoPlayerViewModel()
        model.load(url: url)
        defer { model.closeMedia() }
        for _ in 0..<500 where !model.canTrimSilences { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.canTrimSilences)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TrimSilencesView(viewModel: model))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let undo = try #require(window.undoManager)
        let root = try #require(window.contentView)
        for _ in 0..<100 where !elements(root).contains(where: { label($0) == "Find Pauses" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try press("Find Pauses", in: root)
        for _ in 0..<500 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
        let review = try #require(window.attachedSheet?.contentView)
        func contains(_ name: String) -> Bool { elements(review).contains { label($0) == name } }
        for _ in 0..<100 where !contains("Generate Trim Preview") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(contains("Review 1 Pause"))
        #expect(!contains("Trim preview playhead"))
        if generate {
            try press("Generate Trim Preview", in: review)
            for _ in 0..<1000 where !contains("Trim preview playhead") { try await Task.sleep(for: .milliseconds(10)) }
            try #require(contains("Trim preview playhead"))
        }
        try press("Trim Pauses", in: review)
        for _ in 0..<500 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(window.attachedSheet == nil)
        #expect(model.duration > 2 && model.duration < 2.3)
        try #require(undo.canUndo)
        undo.undo()
        #expect(model.duration == 4)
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

    @Test func pausePreviewUsesExistingPlaybackCommandsAndCustomEditPoints() async throws {
        let (controller, _, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let player = ProjectPlayerViewModel()
        player.prepare(project: controller.project, mediaURLs: controller.resolvedMediaURLs())
        for _ in 0..<500 {
            if player.canControlPlayback && !player.isPreparing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(player.canControlPlayback)
        player.setPreviewEditPoints([
            ProjectEditPoint(time: .zero, hasVideo: false, hasAudio: false),
            ProjectEditPoint(time: ProjectTime(seconds: 0.5), hasVideo: false, hasAudio: true, markerTitle: "Pause 1 edit"),
            ProjectEditPoint(time: ProjectTime(seconds: 1.25), hasVideo: false, hasAudio: true, markerTitle: "Pause 2 edit"),
            ProjectEditPoint(time: ProjectTime(seconds: 2), hasVideo: false, hasAudio: false)])
        player.scopeKeyboardCommands(to: { true })
        defer { player.stopMixerPlayback(); player.scopeKeyboardCommands(to: { false }) }
        func key(_ text: String, _ code: UInt16, window: NSWindow? = nil) throws -> NSEvent? {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            return player.handleEditorKeyEvent(event)
        }
        func expectPosition(_ seconds: Double) async throws {
            for _ in 0..<100 {
                if abs(player.precisePlayhead.seconds - seconds) < 0.01 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(abs(player.precisePlayhead.seconds - seconds) < 0.01)
        }
        #expect(try key("'", 39) == nil)
        try await expectPosition(0.5)
        #expect(try key("'", 39) == nil)
        try await expectPosition(1.25)
        #expect(try key(";", 41) == nil)
        try await expectPosition(0.5)
        #expect(try key("", 119) == nil)
        try await expectPosition(2)
        #expect(try key("", 115) == nil)
        try await expectPosition(0)
        func settlePlayback(_ playing: Bool) async throws {
            for _ in 0..<100 {
                if player.isPlaying == playing { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(player.isPlaying == playing)
        }
        #expect(try key("l", 37) == nil)
        #expect(player.player.rate > 0)
        try await settlePlayback(true)
        _ = try key("k", 40)
        try await settlePlayback(false)
        #expect(player.player.rate == 0)
        _ = try key("j", 38)
        #expect(player.player.rate < 0)
        try await settlePlayback(true)
        _ = try key("k", 40)
        try await settlePlayback(false)
        _ = try key(" ", 49)
        #expect(player.player.rate > 0)
        try await settlePlayback(true)
        _ = try key(" ", 49)
        #expect(player.player.rate == 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        window.contentView = text
        window.makeFirstResponder(text)
        for (character, code) in [("j", UInt16(38)), ("k", 40), ("l", 37), (";", 41), ("'", 39), (" ", 49)] {
            #expect(try key(character, code, window: window) != nil)
        }
        #expect(player.player.rate == 0)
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
