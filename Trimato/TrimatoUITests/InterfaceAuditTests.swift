import AppKit
import XCTest

@MainActor
final class InterfaceAuditTests: XCTestCase {
    private let waitTime: TimeInterval = 7

    func testLightLandscapeAtStandardText() async throws {
        try await audit(textSize: 100, appearance: "light", portrait: false)
    }

    func testDarkPortraitAtLargestText() async throws {
        try await audit(textSize: 200, appearance: "dark", portrait: true)
    }

    func testSettingsBeforeAndAfterClosingProjectTools() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrimatoWindows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let projectURL = try await InterfaceAuditFixture.make(in: root, portrait: false)
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-autoSaveEnabled", "NO"]
        app.launch()
        defer { app.terminate() }
        try require(app.windows["Trimato"])
        try await openProject(projectURL)
        let project = app.windows.matching(NSPredicate(format: "title CONTAINS %@", "Layout Audit")).firstMatch
        try require(project)

        func openSettings() throws -> XCUIElement {
            app.typeKey(",", modifierFlags: .command)
            let settings = app.windows["com_apple_SwiftUI_Settings_window"]
            try require(settings)
            return settings
        }

        func closeKeySettings(_ settings: XCUIElement, after action: String) {
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(settings.waitForNonExistence(timeout: 3), "Settings did not receive Command-W after \(action)")
            XCTAssertTrue(project.exists, "The project closed after \(action)")
        }

        closeKeySettings(try openSettings(), after: "opening Settings from the Editor")
        for tool in ["Mixer", "Track Cutting Board"] {
            func openTool() throws -> XCUIElement {
                let window: XCUIElement
                if tool == "Mixer" {
                    XCTAssertTrue(choose("Playback", item: "Mixer…", in: app))
                    window = app.windows["Mixer"]
                } else {
                    XCTAssertTrue(press("Track Actions", in: project))
                    XCTAssertTrue(press("Open Track in Cutting Board…", in: app))
                    window = app.windows.matching(NSPredicate(format: "title CONTAINS %@", tool)).firstMatch
                }
                try require(window)
                return window
            }

            let active = try openTool()
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(active.waitForNonExistence(timeout: 3), "\(tool) did not close as the key window")
            closeKeySettings(try openSettings(), after: "closing the active \(tool)")

            let background = try openTool()
            let settings = try openSettings()
            let closeButton = background.buttons["_XCUI:CloseWindow"]
            try require(closeButton)
            closeButton.click()
            XCTAssertTrue(background.waitForNonExistence(timeout: 3), "The background \(tool) did not close")
            closeKeySettings(settings, after: "closing the background \(tool)")
        }
    }

    func testSettingsAtLargestText() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-interfaceTextSize", "200", "-appearance", "dark"]
        app.launch()
        defer { app.terminate() }

        let closeWelcome = app.windows["Trimato"].buttons["_XCUI:CloseWindow"]
        try require(closeWelcome)
        closeWelcome.click()
        auditSettings(app: app)
    }

    private func audit(textSize: Int, appearance: String, portrait: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrimatoLayout-\(UUID().uuidString)")
        let projectURL = try await InterfaceAuditFixture.make(in: root, portrait: portrait)
        let app = XCUIApplication()
        app.launchArguments = [
            "-ApplePersistenceIgnoreState", "YES", "-interfaceTextSize", String(textSize),
            "-appearance", appearance, "-portraitVideo", portrait ? "YES" : "NO",
            "-showAudioWaveforms", "YES", "-autoSaveEnabled", "NO", "-trimato-support-ui-tests"
        ]
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }

        let welcome = app.windows["Trimato"]
        try require(welcome)
        inspect(welcome, name: "Welcome", controls: [
            "trimato.launcher.new-project", "trimato.launcher.trim-clip", "trimato.launcher.open-project"
        ])
        try await openProject(projectURL)
        let project = app.windows.matching(NSPredicate(format: "title CONTAINS %@", "Layout Audit")).firstMatch
        try require(project)
        inspect(project, name: portrait ? "Portrait Editor" : "Landscape Editor",
                controls: ["Import Files…", "Import Image Sequence…", "Project timecode", "Mark In", "Track Actions"])

        if textSize == 200 {
            inspectNarrowEditor(project)
        }

        app.typeKey("i", modifierFlags: .command)
        let info = app.windows["Layout Audit Info"]
        inspect(info, name: "Get Info", controls: ["Name: Layout Audit"])
        close(info, via: app)

        if choose("Playback", item: "Mixer…", in: app) {
            let mixer = app.windows["Mixer"]
            try require(mixer)
            XCTAssertGreaterThanOrEqual(mixer.frame.width, 440)
            XCTAssertGreaterThanOrEqual(mixer.frame.height, 540)
            inspect(mixer, name: "Mixer", controls: ["Close"])
            close(mixer, via: app)
        } else {
            XCTFail("Mixer did not open")
        }

        XCTAssertTrue(press("trimato.editor.mark-in", in: project))
        XCTAssertTrue(press("trimato.editor.go-to-end", in: project))
        XCTAssertTrue(press("trimato.editor.mark-out", in: project))
        for (key, title) in [("c", "Captioner"), ("d", "Describer"), ("v", "Voicer")] {
            app.typeKey(key, modifierFlags: [.command, .shift])
            let tool = window(containing: title, in: app)
            if tool.waitForExistence(timeout: 3) {
                inspect(tool, name: title)
                _ = press("Cancel", in: tool)
            } else {
                XCTFail("\(title) did not open")
                capture(project, name: "\(title) - entry failed")
                _ = press("OK", in: app)
            }
        }
        _ = press("trimato.editor.clear-in", in: project)
        _ = press("trimato.editor.clear-out", in: project)

        for (asset, title) in [(portrait ? "Portrait" : "Landscape", "Video Cutting Board"),
                               ("Tone", "Audio Cutting Board"), ("Still", "Image Cutting Board")] {
            openCuttingBoard(asset: asset, title: title, project: project, app: app)
        }

        if press("Track Actions", in: project), press("Open Track in Cutting Board…", in: app) {
            let track = app.windows.matching(NSPredicate(format: "title CONTAINS[c] %@", "Track Cutting Board")).firstMatch
            inspect(track, name: "Track Cutting Board", controls: ["Mark In", "Mark Out"])
            close(track, via: app)
        } else {
            XCTFail("The Track Cutting Board did not open from Track Actions")
        }
        app.typeKey("e", modifierFlags: .command)
        let save = project.sheets.firstMatch
        inspect(save, name: "Export Project save panel", controls: ["Cancel", "Include captions", "Captions"])
        if save.exists {
            let captions = element("Captions", in: save)
            let cancel = element("Cancel", in: save)
            if captions.exists, cancel.exists {
                XCTAssertLessThan(captions.frame.maxY, cancel.frame.minY)
            }
        }
        if save.exists { _ = press("Cancel", in: save) }
        if press("Import Files…", in: project) {
            let open = project.sheets.firstMatch
            inspect(open, name: "Import media file panel", controls: ["Cancel"])
            if open.exists { _ = press("Cancel", in: open) }
        } else {
            XCTFail("Import Files did not open")
        }

        auditSecondaryWindows(app: app, project: project, welcome: welcome)
    }

    private func auditSecondaryWindows(app: XCUIApplication, project: XCUIElement, welcome: XCUIElement) {
        if choose("Trimato", item: "About Trimato", in: app) {
            let about = app.windows["About Trimato"]
            inspect(about, name: "About", controls: ["View FFmpeg License"])
            close(about, via: app)
        } else {
            XCTFail("About Trimato did not open")
        }
        close(project, via: app)
        if press("Support Trimato…", in: welcome) {
            let support = app.windows["Support Trimato"]
            inspect(support, name: "Support", controls: ["Close"])
            close(support, via: app)
        } else {
            XCTFail("Support Trimato was unavailable after closing the project")
        }
        let closeWelcome = welcome.buttons["_XCUI:CloseWindow"]
        if closeWelcome.exists { closeWelcome.click() }
        auditSettings(app: app)
    }

    private func auditSettings(app: XCUIApplication) {
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["com_apple_SwiftUI_Settings_window"]
        guard settings.waitForExistence(timeout: waitTime) else {
            XCTFail("Settings did not open")
            return
        }
        let tabs = [
            ("General", "Show Audio Waveforms"), ("Audio", "Record Test"), ("Video", "Preserve HDR"),
            ("Accessibility", "trimato.settings.interface-text-size"), ("Storage", "Refresh storage usage")
        ]
        for (tab, control) in tabs {
            let button = settings.buttons[tab]
            if button.waitForExistence(timeout: 3) { button.click() }
            if element(control, in: settings).waitForExistence(timeout: 3) {
                inspect(settings, name: "Settings - \(tab)", controls: [control])
            } else {
                XCTFail("Settings - \(tab) did not show \(control)")
                if settings.exists { capture(settings, name: "Settings - \(tab) - entry failed") }
            }
        }
        close(settings, via: app)
    }

    private func inspectNarrowEditor(_ project: XCUIElement) {
        let origin = project.coordinate(withNormalizedOffset: .zero)
        let width = project.frame.width
        let middle = project.frame.height / 2
        let edge = origin.withOffset(CGVector(dx: width - 1, dy: middle))
        let narrow = origin.withOffset(CGVector(dx: 849, dy: middle))
        edge.click(forDuration: 0.1, thenDragTo: narrow)
        XCTAssertLessThanOrEqual(project.frame.width, 875)
        inspect(project, name: "Narrow Editor", controls: ["Mark In", "Track Actions"])
        let resizedEdge = project.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: -1, dy: 0))
        resizedEdge.click(forDuration: 0.1, thenDragTo: edge)
    }

    private func openCuttingBoard(asset: String, title: String, project: XCUIElement, app: XCUIApplication) {
        let row = project.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND title == %@", "trimato.project-source.asset.", asset
        )).firstMatch
        guard row.waitForExistence(timeout: 3) else {
            XCTFail("\(asset) source was not available for \(title)")
            return
        }
        row.click()
        app.typeKey(.return, modifierFlags: [])
        let board = app.windows.matching(NSPredicate(format: "title CONTAINS[c] %@", title)).firstMatch
        let controls = title == "Image Cutting Board" ? ["Image Cutting Board", "Close"] : ["Play", "Mark In"]
        inspect(board, name: title, controls: controls)
        if title == "Audio Cutting Board", board.exists {
            let trim = element("Trim Silences…", in: board)
            let marker = element("Mark In", in: board)
            if trim.exists, marker.exists {
                XCTAssertFalse(trim.frame.intersects(marker.frame), "Trim Silences and Mark In overlap")
            }
            if press("Add Effect…", in: board) {
                let effects = board.sheets.firstMatch
                inspect(effects, name: "Audio Cutting Board - Add Effect", controls: ["Effect", "Cancel", "Add"])
                if effects.exists { _ = press("Cancel", in: effects) }
            }
            let export = element("Export Clip…", in: board)
            if export.exists && !board.frame.contains(export.frame) {
                let scroll = board.scrollViews.firstMatch
                if scroll.exists { scroll.scroll(byDeltaX: 0, deltaY: -460) }
            }
            inspect(board, name: "Audio Cutting Board - Export", controls: ["Export Clip…", "Add to Timeline"])
        }
        close(board, via: app)
    }

    private func openProject(_ url: URL) async throws {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.marconius.trimato")
        let appURL = try XCTUnwrap(running.first?.bundleURL, "Could not find the running test build")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        let opened = try await NSWorkspace.shared.open([url], withApplicationAt: appURL,
                                                       configuration: configuration)
        XCTAssertEqual(opened.processIdentifier, running.first?.processIdentifier)
    }

    private func element(_ label: String, in container: XCUIElement) -> XCUIElement {
        container.descendants(matching: .any).matching(identifier: label).firstMatch
    }

    private func window(containing label: String, in app: XCUIApplication) -> XCUIElement {
        app.windows.containing(.any, identifier: label).firstMatch
    }

    private func require(_ element: XCUIElement) throws {
        _ = try XCTUnwrap(element.waitForExistence(timeout: waitTime) ? element : nil,
                          "Missing required element: \(element)")
    }

    @discardableResult
    private func press(_ label: String, in container: XCUIElement) -> Bool {
        let target = element(label, in: container)
        guard target.waitForExistence(timeout: 1.5), target.isEnabled else { return false }
        target.click()
        return true
    }

    private func choose(_ menu: String, item: String, in app: XCUIApplication) -> Bool {
        let top = app.menuBars.menuBarItems[menu].firstMatch
        guard top.waitForExistence(timeout: 2) else { return false }
        top.click()
        let action = top.menuItems[item].firstMatch
        if action.waitForExistence(timeout: 2), action.isEnabled {
            action.click()
            return true
        }
        app.typeKey(.escape, modifierFlags: [])
        return false
    }

    private func close(_ window: XCUIElement, via app: XCUIApplication) {
        if window.exists { app.typeKey("w", modifierFlags: .command) }
    }

    private func inspect(_ window: XCUIElement, name: String, controls: [String] = []) {
        guard window.waitForExistence(timeout: waitTime) else {
            XCTFail("\(name) did not appear")
            return
        }
        capture(window, name: name)
        let bounds = window.frame.insetBy(dx: -1, dy: -1)
        for label in controls {
            let control = element(label, in: window)
            guard control.exists else {
                XCTFail("\(name): missing \(label)")
                continue
            }
            XCTAssertFalse(control.frame.isEmpty, "\(name): \(label) has no visible frame")
            XCTAssertTrue(bounds.contains(control.frame), "\(name): \(label) is clipped (\(control.frame) in \(bounds))")
        }
    }

    private func capture(_ window: XCUIElement, name: String) {
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
