import AppKit
import AVFoundation
import SwiftUI
import Testing
@testable import Trimato

@MainActor
@Suite(.serialized)
struct KeyboardNavigationTests {
	@Test func cuttingBoardLabelsFollowTheClipTrackAndDestination() throws {
		let length = ProjectTime(seconds: 2)
		let segments = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: length))]
		let movie = MediaAssetRecord(name: "Movie", originalPath: "", duration: length, naturalWidth: 128,
			naturalHeight: 72, frameRate: 30, hasAudio: true, sourceEdit: segments, playbackMode: .nativePassthrough)
		var image = movie
		image.id = UUID()
		image.image = ImageAppearance()
		let videoClip = TimelineClip(assetID: movie.id, name: "Picture", segments: segments)
		let audioClip = TimelineClip(assetID: movie.id, name: "Linked sound", segments: segments)
		let imageClip = TimelineClip(assetID: image.id, name: "Photo", segments: segments, timelineStart: length)
		var project = TrimatoProject()
		project.media = [movie, image]
		project.tracks = [TimelineTrack(name: "Video", kind: .video, clips: [videoClip, imageClip]),
			TimelineTrack(name: "Audio", kind: .audio, clips: [audioClip])]
		#expect(ClipEditorMediaKind.openTitle(clipID: videoClip.id, project: project, opensGroup: false) == "Open Video Cutting Board")
		#expect(ClipEditorMediaKind.openTitle(clipID: audioClip.id, project: project, opensGroup: false) == "Open Audio Cutting Board")
		#expect(ClipEditorMediaKind.openTitle(clipID: imageClip.id, project: project, opensGroup: false) == "Open Image Cutting Board")
		#expect(ClipEditorMediaKind.openTitle(clipID: videoClip.id, project: project, opensGroup: true) == "Open Clips Cutting Board")
	}

    private func navigationFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func loadedNavigationPlayer(_ url: URL) async throws -> VideoPlayerViewModel {
        let model = VideoPlayerViewModel(announcementHandler: { _ in })
        model.player.isMuted = true
        let source = MediaSource.native(url: url, asset: AVURLAsset(url: url), contentType: nil,
            mode: .nativePassthrough, hasVideo: false, hasAudio: true)
        model.load(url: url, preparedSource: source)
        for _ in 0..<500 where model.isLoadingMedia { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.hasMedia && !model.isLoadingMedia)
        model.scopeKeyboardCommands { true }
        return model
    }

    private func punctuation(_ character: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: false, keyCode: character == ";" ? 41 : 39))
    }

    private func expectPosition(_ model: VideoPlayerViewModel, _ time: CMTime) async throws {
        for _ in 0..<200 {
            if abs(model.player.currentTime().seconds - time.seconds) < 0.00001,
               abs(model.currentTime - time.seconds) < 0.00001 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(model.player.currentTime().seconds - time.seconds) < 0.00001)
        #expect(abs(model.currentTime - time.seconds) < 0.00001)
        #expect(model.player.rate == 0)
    }

    @Test func punctuationNavigationAdvancesPastFractionalMarkersAndHandlesRapidPresses() async throws {
        let url = try navigationFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = try await loadedNavigationPlayer(url)
        defer { model.closeMedia() }
        let inTime = CMTime(value: 4_001, timescale: 48_000)
        let outTime = CMTime(value: 8_003, timescale: 48_000)
        let end = CMTime(seconds: 2, preferredTimescale: 48_000)
        model.setInMarker(at: inTime)
        model.setOutMarker(at: outTime)
        for target in [inTime, outTime, end] {
            #expect(model.handleKeyEvent(try punctuation("'")) == nil)
            try await expectPosition(model, target)
        }
        for target in [outTime, inTime, .zero] {
            #expect(model.handleKeyEvent(try punctuation(";")) == nil)
            try await expectPosition(model, target)
        }
        for _ in 0..<3 { #expect(model.handleKeyEvent(try punctuation("'")) == nil) }
        try await expectPosition(model, end)
        for _ in 0..<3 { #expect(model.handleKeyEvent(try punctuation(";")) == nil) }
        try await expectPosition(model, .zero)
        model.seek(to: 0.5)
        try await expectPosition(model, CMTime(seconds: 1, preferredTimescale: 600))
        #expect(model.handleKeyEvent(try punctuation(";")) == nil)
        try await expectPosition(model, outTime)
    }

    @Test func punctuationNavigationVisitsJoinsCreatedByCuttingBoardDeletions() async throws {
        let url = try navigationFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = try await loadedNavigationPlayer(url)
        defer { model.closeMedia() }
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }
        for (start, end) in [(0.5, 0.75), (1.0, 1.25)] {
            model.setInMarker(at: time(start)); model.setOutMarker(at: time(end))
            model.deleteSelection()
            for _ in 0..<500 where model.isApplyingEdit { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!model.isApplyingEdit)
        }
        #expect(abs(model.duration - 1.5) < 0.00001)
        model.goToStart()
        try await expectPosition(model, .zero)
        for target in [0.5, 1, 1.5] {
            #expect(model.handleKeyEvent(try punctuation("'")) == nil)
            try await expectPosition(model, time(target))
        }
        for target in [1.0, 0.5, 0] {
            #expect(model.handleKeyEvent(try punctuation(";")) == nil)
            try await expectPosition(model, time(target))
        }
    }

    private func event(_ code: UInt16, modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false,
                       window: NSWindow? = nil) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code))
    }

    @Test func timelineSelectionFollowsKeyboardFocusAndClearsOnTrackChange() async throws {
        let duration = ProjectTime(seconds: 2)
        let url = try navigationFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = MediaAssetRecord(name: "Clip", originalPath: url.path, duration: duration,
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
            playbackMode: .nativePassthrough)
        var project = TrimatoProject()
        project.media = [asset]
        let ids = try (0..<4).map { _ in try project.append(asset: asset) }
        let track = try #require(project.tracks.first { $0.clips.contains { $0.id == ids[0] } })
        var announcements: [String] = []
        let controller = ProjectController(document: ProjectDocument(project: project)) { _, notification, info in
            if notification == .announcementRequested, let message = info[.announcement] as? String {
                announcements.append(message)
            }
        }
        controller.activeTimelineTrackID = track.id
        var opened: [EditorSelection] = []
        var mountedTimeline: ProjectTimelineView?
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SelectionTestHost(controller: controller,
            open: { opened.append($0) }, mounted: { mountedTimeline = $0 }))
        defer { window.close() }
        let saveCoordinator = ProjectWindowSaveCoordinator(projectDocument: controller.document)
        saveCoordinator.attach(to: window)
        controller.installSaveCoordinator(saveCoordinator)
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<100 where mountedTimeline == nil { try await Task.sleep(for: .milliseconds(10)) }
        let timeline = try #require(mountedTimeline)
        let coordinator = TimelineKeyboardBridge.Coordinator()
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: nil, keyboardSelection: nil,
            movingClipID: nil, perform: timeline.performTimelineKey)
        func press(_ index: Int, modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> Bool {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "s",
                charactersIgnoringModifiers: "s", isARepeat: repeating, keyCode: 1))
            return coordinator.handleKey(key, voiceOver: false, editingText: false,
                currentKeyboardFocus: .clip(ids[index]), useLiveKeyboardFocus: true) == nil
        }

        func collection(in view: NSView) -> NSCollectionView? {
            if let list = view as? NSCollectionView { return list }
            return view.subviews.lazy.compactMap { collection(in: $0) }.first
        }
        let content = try #require(window.contentView)
        let list = try #require(collection(in: content))
        func attribute(_ element: NSObject, _ key: String, _ fallback: NSAccessibility.Attribute) -> Any? {
            if element.responds(to: NSSelectorFromString(key)) { return element.value(forKey: key) }
            return element.accessibilityAttributeValue(fallback)
        }
        func button(in element: NSObject, identifier: String) -> NSObject? {
            if attribute(element, "accessibilityIdentifier", .identifier) as? String == identifier,
               attribute(element, "accessibilityRole", .role) as? String == "AXButton" { return element }
            let children = attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? []
            return children.lazy.compactMap { button(in: $0, identifier: identifier) }.first
        }
        func checkSelection(_ expected: Set<Int>) async throws {
            for index in ids.indices {
                let path = IndexPath(item: index, section: 0)
                list.scrollToItems(at: [path], scrollPosition: .centeredHorizontally)
                let identifier = TimelineElementAccessibilityIdentifier.clip(ids[index])
                var found: NSObject?
                for _ in 0..<100 {
                    list.layoutSubtreeIfNeeded()
                    if let view = list.item(at: path)?.view {
                        found = button(in: view, identifier: identifier)
                    }
                    if let found, ((attribute(found, "isAccessibilitySelected", .selected) as? Bool) ?? false) == expected.contains(index) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let clip = try #require(found, "Missing hosted clip button at index \(index)")
                #expect(((attribute(clip, "isAccessibilitySelected", .selected) as? Bool) ?? false) == expected.contains(index))
                #expect((attribute(clip, "accessibilityHelp", .help) as? String ?? "").isEmpty)
                #expect(!(attribute(clip, "accessibilityValue", .value) as? String ?? "").contains("Selected"))
            }
        }

        #expect(try press(0))
        #expect(announcements == ["Selected"])
        try await checkSelection([0])
        #expect(try press(2))
        #expect(try press(2, repeating: true))
        #expect(announcements == ["Selected", "Selected"])
        #expect(controller.selectedEditingClipIDs == [ids[0], ids[2]])
        try await checkSelection([0, 2])
        #expect(try !press(1, modifiers: .command))
        #expect(try press(0))
        #expect(announcements == ["Selected", "Selected", "Deselected"])
        #expect(controller.selectedEditingClipIDs == [ids[2]])
        try await checkSelection([2])
        #expect(opened.isEmpty)
        #expect(controller.movingTimelineClipID == nil)
        #expect(controller.project == project)
        let menuProvider = try #require(list.dataSource as? TimelineClipsCollection.Coordinator)
        var menuItem: NSMenuItem?
        for _ in 0..<100 where menuItem == nil {
            try await Task.sleep(for: .milliseconds(10))
            menuItem = menuProvider.menuForSelectedItem(target: .clip(ids[2]))?.item(withTitle: "Deselect Clip")
        }
        let item = try #require(menuItem)
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
        #expect(announcements == ["Selected", "Selected", "Deselected", "Deselected"])
        #expect(controller.selectedEditingClipIDs.isEmpty)
        #expect(try press(0))
        #expect(try press(2))
        var groupMenu: NSMenu?
        for _ in 0..<100 where groupMenu == nil {
            try await Task.sleep(for: .milliseconds(10))
            let menu = menuProvider.menuForSelectedItem(target: .clip(ids[1]))
            if menu?.item(withTitle: "Deselect All Clips") != nil { groupMenu = menu }
        }
        let group = try #require(groupMenu)
		let open = try #require(group.item(withTitle: "Open Clips Cutting Board"))
        window.makeKeyAndOrderFront(nil)
        #expect(NSApp.sendAction(try #require(open.action), to: open.target, from: open))
        let editor = try #require(NSApp.windows.compactMap { $0.windowController as? TrackCuttingBoardWindowController }
            .first { $0.session.controller === controller })
        defer { editor.close() }
        #expect(editor.window?.title == "Clips Cutting Board")
        #expect(editor.timelineReturn?.target == .clip(ids[1]))
        let preview = try editor.session.previewProject()
        #expect(preview.track(id: track.id)?.sortedClips.map(\.id) == [ids[0], ids[2]])
        #expect(opened.isEmpty)
        try #require(editor.window?.isKeyWindow == true && NSApp.isActive)
        editor.close()
        for _ in 0..<100 where controller.timelineFocusRestoreTarget != .clip(ids[1]) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.timelineFocusRestoreTarget == .clip(ids[1]))
        timeline.performTimelineKey(.openEditor, .clip(ids[1]))
        #expect(opened == [.timelineClip(ids[1])])
        #expect(controller.selectedEditingClipIDs == [ids[0], ids[2]])
        for id in ids {
            #expect(menuProvider.menuForSelectedItem(target: .clip(id))?.item(withTitle: "Deselect All Clips") != nil)
        }
        let pickupMenu = try #require(menuProvider.menuForSelectedItem(target: .clip(ids[2])))
        let pickup = try #require(pickupMenu.item(withTitle: "Select Clips for Moving"))
        #expect(NSApp.sendAction(try #require(pickup.action), to: pickup.target, from: pickup))
        #expect(controller.movingClipIDs == [ids[0], ids[2]])
        let dropMenu = try #require(menuProvider.menuForSelectedItem(target: .clip(ids[3])))
        let after = try #require(dropMenu.item(withTitle: "Move To…")?.submenu?.item(withTitle: "After"))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        undo.beginUndoGrouping()
        #expect(NSApp.sendAction(try #require(after.action), to: after.target, from: after))
        undo.endUndoGrouping()
        #expect(controller.project.track(id: track.id)?.sortedClips.map(\.id) == [ids[1], ids[3], ids[0], ids[2]])
        #expect(controller.project.timelineClip(id: ids[0])?.timelineStart == controller.project.timelineClip(id: ids[3])?.timelineEnd)
        #expect(controller.project.timelineClip(id: ids[2])?.timelineStart == controller.project.timelineClip(id: ids[0])?.timelineEnd)
        #expect(controller.selectedEditingClipIDs == [ids[0], ids[2]])
        #expect(undo.undoActionName == "Move Timeline Clips")
        undo.undo()
        #expect(controller.project == project)
        let clear = try #require(group.item(withTitle: "Deselect All Clips"))
        #expect(NSApp.sendAction(try #require(clear.action), to: clear.target, from: clear))
        #expect(controller.selectedEditingClipIDs.isEmpty)
        #expect(try press(0))
        undo.beginUndoGrouping()
        controller.addTrack(kind: .audio, name: "Another track")
        undo.endUndoGrouping()
        try #require(controller.activeTimelineTrackID != track.id)
        controller.toggleEditingClip(id: ids[0])
        #expect(controller.selectedEditingClipIDs.isEmpty)
        controller.activeTimelineTrackID = track.id
        #expect(controller.selectedEditingClipIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    func cuttingBoardJumpsTenFramesAndEndpointsWithoutShuttle(video: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(video ? "navigation.mov" : "navigation.wav")
        let input = video ? ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=2", "-c:v", "prores_ks", "-an"]
            : ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "2", "-c:a", "pcm_s16le"]
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-y"] + input + [url.path])
        let player = VideoPlayerViewModel()
        player.player.isMuted = true
        player.load(url: url)
        for _ in 0..<1000 where player.isLoadingMedia || !player.hasMedia {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(player.hasMedia && !player.isLoadingMedia)
        defer { player.player.pause() }
        let step = 10.0 / (video ? 24 : 30)
        func check(_ expected: Double) async throws {
            for _ in 0..<100 {
                if abs(player.player.currentTime().seconds - expected) < 0.005 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(abs(player.player.currentTime().seconds - expected) < 0.005)
            #expect(player.player.rate == 0)
        }
        #expect(player.handleKeyEvent(try event(124, modifiers: .shift)) == nil)
        try await check(step)
        #expect(player.handleKeyEvent(try event(124, modifiers: .shift, repeating: true)) == nil)
        try await check(step * 2)
        #expect(player.handleKeyEvent(try event(123, modifiers: .shift)) == nil)
        try await check(step)
        #expect(player.handleKeyEvent(try event(115, modifiers: .function)) == nil)
        try await check(0)
        #expect(player.handleKeyEvent(try event(123, modifiers: .shift)) == nil)
        try await check(0)
        #expect(player.handleKeyEvent(try event(119)) == nil)
        try await check(2)
        #expect(player.handleKeyEvent(try event(124, modifiers: .shift)) == nil)
        try await check(2)
        #expect(player.handleKeyEvent(try event(123, modifiers: .shift)) == nil)
        try await check(2 - step)
        let voiceOver = try event(124, modifiers: [.control, .option, .shift])
        #expect(player.handleKeyEvent(voiceOver) === voiceOver)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let editor = NSTextView(frame: window.contentLayoutRect)
        window.contentView = editor
        window.makeFirstResponder(editor)
        defer { window.close() }
        for code: UInt16 in [123, 124, 115, 119] {
            let editing = try event(code, modifiers: code == 123 || code == 124 ? .shift : [], window: window)
            #expect(player.handleKeyEvent(editing) === editing)
        }
    }

    @Test func projectKeyboardJumpsAndEndpointsKeepTheTimelineUnchanged() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-y", "-f", "lavfi",
            "-i", "anullsrc=r=48000:cl=stereo", "-t", "2", "-c:a", "pcm_s16le", url.path])
        let asset = MediaAssetRecord(name: "Navigation", originalPath: url.path,
            duration: ProjectTime(seconds: 2), hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2)))],
            playbackMode: .nativePassthrough)
        var project = TrimatoProject()
        project.media = [asset]
        _ = try project.append(asset: asset)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let player = ProjectPlayerViewModel()
        player.player.isMuted = true
        player.prepare(project: project, mediaURLs: [asset.id: url])
        for _ in 0..<500 where !player.canControlPlayback { try await Task.sleep(for: .milliseconds(10)) }
        try #require(player.canControlPlayback)
        controller.installProjectPlayer(player)
        player.scopeKeyboardCommands { true }
        defer { player.player.pause() }
        let snapshot = controller.project
        let jumps: [(UInt16, NSEvent.ModifierFlags, Bool, Double)] = [
            (124, .shift, false, 1.0 / 3), (124, .shift, true, 2.0 / 3),
            (123, .shift, false, 1.0 / 3), (115, .function, false, 0),
            (123, .shift, false, 0), (119, [], false, 2),
            (124, .shift, false, 2), (123, .shift, false, 2 - 1.0 / 3)
        ]
        for (code, modifiers, repeatKey, seconds) in jumps {
            #expect(player.handleEditorKeyEvent(try event(code, modifiers: modifiers, repeating: repeatKey)) == nil)
            #expect(abs(player.currentTime.seconds - seconds) < 0.001)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.project == snapshot)
        let voiceOver = try event(124, modifiers: [.control, .option, .shift])
        #expect(player.handleEditorKeyEvent(voiceOver) === voiceOver)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let editor = NSTextView(frame: window.contentLayoutRect)
        window.contentView = editor
        window.makeFirstResponder(editor)
        defer { window.close() }
        for code: UInt16 in [123, 124, 115, 119] {
            let editing = try event(code, modifiers: code == 123 || code == 124 ? .shift : [], window: window)
            #expect(player.handleEditorKeyEvent(editing) === editing)
        }
    }

    @Test(arguments: [24.0, 30, 60, 120])
    func projectTenFrameDistanceUsesProjectRateAndStopsAtEndpoints(rate: Double) {
        let start = ProjectTime(seconds: 1)
        let duration = ProjectTime(seconds: 2)
        let forward = ProjectPlayerViewModel.frameStepDestination(current: start, duration: duration,
            frameRate: rate, forward: true, frames: 10)
        let backward = ProjectPlayerViewModel.frameStepDestination(current: start, duration: duration,
            frameRate: rate, forward: false, frames: 10)
        #expect(abs(forward.seconds - (1 + 10 / rate)) < 0.0001)
        #expect(abs(backward.seconds - (1 - 10 / rate)) < 0.0001)
        #expect(ProjectPlayerViewModel.frameStepDestination(current: .zero, duration: duration,
            frameRate: rate, forward: false, frames: 10) == .zero)
        #expect(ProjectPlayerViewModel.frameStepDestination(current: duration, duration: duration,
            frameRate: rate, forward: true, frames: 10) == duration)
        for code: UInt16 in [115, 119] {
            #expect(ProjectPlayerViewModel.recognizesEditorKeyboardCommand(type: .keyDown, keyCode: code,
                character: nil, modifiers: .function))
            #expect(!ProjectPlayerViewModel.recognizesEditorKeyboardCommand(type: .keyDown, keyCode: code,
                character: nil, modifiers: [.control, .option]))
        }
    }
}

private struct SelectionTestHost: View {
    @Namespace private var links
    let controller: ProjectController
    let open: (EditorSelection) -> Void
    let mounted: (ProjectTimelineView) -> Void

    var body: some View {
        let timeline = ProjectTimelineView(controller: controller, openClipEditor: open, workspacePaneLinks: links)
        timeline.onAppear { mounted(timeline) }
    }
}
