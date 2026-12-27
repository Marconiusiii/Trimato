import AppKit
import AVFoundation
import Combine
import Foundation
import Testing
@testable import Trimato

@Suite("Project playback", .serialized)
@MainActor
struct ProjectPlaybackTests {
    @Test func missingVoiceOverMenuTargetIsNotReportedAsHandled() {
        var called = false
        let keyboardClip = TimelineElementSelection.clip(UUID())
        let handled = TimelineContextMenuRouting.present(voiceOver: true,
            accessibilityFocus: nil, keyboardFocus: keyboardClip) { _ in
                called = true
                return true
            }
        #expect(!handled)
        #expect(!called)
    }

    @Test func menuRoutingReportsPresentationFailureAndUsesTheVoiceOverTarget() {
        let target = TimelineElementSelection.clip(UUID())
        for opened in [false, true] {
            var presented: TimelineElementSelection?
            let handled = TimelineContextMenuRouting.present(voiceOver: true,
                accessibilityFocus: target, keyboardFocus: .clip(UUID())) { selection in
                    presented = selection
                    return opened
                }
            #expect(presented == target)
            #expect(handled == opened)
        }
    }

    @Test func singleClipMenuUsesCurrentIdentityAndRejectsRecycledContent() {
        let host = TimelineCollectionButton(frame: NSRect(x: 0, y: 0, width: 200, height: 72))
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        let first = TimelineElementSelection.clip(UUID())
        let replacement = TimelineElementSelection.clip(UUID())
        var menuTarget: TimelineElementSelection?
        func configure(_ selection: TimelineElementSelection) {
            host.configure(model: TimelineCollectionItemModel(selection: selection, title: "Black",
                subtitle: nil, accessibilityValue: "", accessibilityHint: "", isSelected: false, isTransition: false),
                nativeFocus: nil, activate: { _ in }, focus: { _ in }, menu: { target in
                    menuTarget = target
                    let menu = NSMenu()
                    menu.addItem(withTitle: "Remove from Timeline", action: nil, keyEquivalent: "")
                    return menu
                })
        }
        var presentations = 0
        configure(first)
        #expect(host.showClipMenu(for: first) { _, _ in presentations += 1 })
        #expect(menuTarget == first)
        configure(replacement)
        #expect(!host.showClipMenu(for: first) { _, _ in presentations += 1 })
        #expect(host.showClipMenu(for: replacement) { _, _ in presentations += 1 })
        #expect(menuTarget == replacement)
        host.configureEmpty(title: "No clips on this track")
        #expect(!host.showClipMenu(for: replacement) { _, _ in presentations += 1 })
        #expect(presentations == 2)
    }

    @Test func reusedItemIgnoresOldContentFocusDeparture() {
        let focus = TimelineNativeFocus()
        let owner = UUID()
        let oldContent = TimelineElementSelection.transition(UUID())
        let titleClip = TimelineElementSelection.clip(UUID())
        for voiceOver in [false, true] {
            focus.record(oldContent, owner: owner, focused: true, voiceOver: voiceOver)
            focus.record(titleClip, owner: owner, focused: true, voiceOver: voiceOver)
            focus.record(oldContent, owner: owner, focused: false, voiceOver: voiceOver)
        }
        focus.remove(owner: owner, selection: oldContent)
        #expect(focus.keyboardSelection == titleClip)
        #expect(focus.voiceOverSelection == titleClip)
        focus.remove(owner: owner, selection: titleClip)
        #expect(focus.keyboardSelection == nil)
        #expect(focus.voiceOverSelection == nil)
    }

    @Test func reusedItemCancelsFocusRequestedForPreviousContent() {
        let request = TimelineItemFocusRequest()
        var evaluatedOldRequest = false
        request.request { evaluatedOldRequest = true; return true }
        request.cancel()
        #expect(!request.consume())
        #expect(!evaluatedOldRequest)
        request.request()
        #expect(request.consume())
        #expect(!request.consume())
    }

    @Test func collectionShortcutCancelsAnOlderQueuedClipRestoration() async {
        let coordinator = TimelineClipsCollection.Coordinator()
        let selection = TimelineElementSelection.clip(UUID())
        let nativeFocus = TimelineNativeFocus()
        let actions = TimelineCollectionActions(
            activate: { _ in }, focus: { _ in }, renameClip: { _ in },
            copyClip: { _ in }, pasteClipAfter: { _ in }, toggleClipMovement: { _ in },
            moveClip: { _, _ in }, canMoveClip: { _, _ in false },
            movePlayheadToCaption: { _ in }, delete: { _ in }, deleteMedia: { _ in })
        func source(item: Int, list: Int) -> TimelineClipsCollection {
            TimelineClipsCollection(items: [], accessibilityLabel: "Timeline Clips",
                focusRequest: item, focusTarget: selection, listFocusRequest: list,
                movingClipID: nil, actions: actions, nativeFocus: nativeFocus)
        }
        func drainQueuedRequests() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        coordinator.update(from: source(item: 1, list: 0))
        coordinator.update(from: source(item: 1, list: 1))
        await drainQueuedRequests()
        #expect(coordinator.pendingFocusTarget == nil)

        // A subsequent explicit edit return still restores the requested clip.
        coordinator.update(from: source(item: 2, list: 1))
        await drainQueuedRequests()
        #expect(coordinator.pendingFocusTarget == selection)

        // The collection shortcut also cancels a clip waiting to be displayed.
        coordinator.update(from: source(item: 2, list: 2))
        #expect(coordinator.pendingFocusTarget == nil)
        await drainQueuedRequests()
        #expect(coordinator.pendingFocusTarget == nil)
    }

    @Test func nativeVoiceOverFocusIsIndependentOfKeyboardSelection() {
        let focus = TimelineNativeFocus()
        let first = TimelineElementSelection.clip(UUID())
        let second = TimelineElementSelection.clip(UUID())
        let firstOwner = UUID(), secondOwner = UUID()
        focus.record(first, owner: firstOwner, focused: true, voiceOver: false)
        focus.record(second, owner: secondOwner, focused: true, voiceOver: true)
        #expect(focus.keyboardSelection == first)
        #expect(focus.voiceOverSelection == second)
        focus.record(first, owner: firstOwner, focused: false, voiceOver: true)
        #expect(focus.voiceOverSelection == second)
        focus.remove(owner: secondOwner)
        #expect(focus.voiceOverSelection == nil)
        #expect(focus.keyboardSelection == first)
    }

    @Test func keyboardCellLookupAndInjectedMovementRouting() throws {
        let clip = TimelineElementSelection.clip(UUID())
        let button = NSButton(frame: .zero)
        guard case .clip(let id) = clip else { return }
        button.setAccessibilityIdentifier(TimelineElementAccessibilityIdentifier.clip(id))
        let cell = try #require(button.cell)
        #expect(cell.controlView === button)
        #expect(TimelineAccessibilityFocus.selection(from: button) == clip)
        #expect(TimelineAccessibilityFocus.selection(from: cell) == clip)

        let coordinator = TimelineKeyboardBridge.Coordinator()
        var moving = false
        var actions: [TimelineKeyAction] = []
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: nil, keyboardSelection: nil, movingClipID: nil) { action, target in
            #expect(target == clip)
            actions.append(action)
            if action == .toggleMovement { moving.toggle() }
        }
        func key(_ type: NSEvent.EventType, _ code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        let space = try key(.keyDown, 49)
        #expect(coordinator.handleKey(space, voiceOver: true, editingText: false,
            currentAccessibilityFocus: TimelineAccessibilityFocus.selection(from: cell)) == nil)
        #expect(moving)
        let perform = try #require(coordinator.bridge).perform
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: nil, keyboardSelection: nil,
            movingClipID: id, perform: perform)
        #expect(coordinator.handleKey(try key(.keyUp, 49), voiceOver: true, editingText: false) == nil)
        #expect(coordinator.handleKey(try key(.keyDown, 124), voiceOver: true, editingText: false,
            currentAccessibilityFocus: TimelineAccessibilityFocus.selection(from: cell)) == nil)
        #expect(coordinator.handleKey(space, voiceOver: true, editingText: false,
            currentAccessibilityFocus: TimelineAccessibilityFocus.selection(from: cell)) == nil)
        #expect(!moving)
        #expect(actions == [.toggleMovement, .later, .toggleMovement])
    }

    @Test func timelineCellLookupDoesNotReuseAClipAfterFocusLeavesOrButtonIsReused() throws {
        let button = NSButton(frame: .zero)
        let firstID = UUID()
        button.setAccessibilityIdentifier(TimelineElementAccessibilityIdentifier.clip(firstID))
        let cell = try #require(button.cell)
        #expect(TimelineAccessibilityFocus.selection(from: cell) == .clip(firstID))
        let nextID = UUID()
        button.setAccessibilityIdentifier(TimelineElementAccessibilityIdentifier.clip(nextID))
        #expect(TimelineAccessibilityFocus.selection(from: cell) == .clip(nextID))
        button.setAccessibilityIdentifier("trimato.timeline.empty")
        #expect(TimelineAccessibilityFocus.selection(from: cell) == nil)
        let editorButton = NSButton(title: "Play", target: nil, action: nil)
        editorButton.setAccessibilityIdentifier("trimato.editor.play-pause")
        #expect(TimelineAccessibilityFocus.selection(from: try #require(editorButton.cell)) == nil)
        #expect(TimelineAccessibilityFocus.selection(from: NSButtonCell()) == nil)
        #expect(TimelineAccessibilityFocus.selection(from: nil) == nil)
    }

    @Test func appendingMarkedVideoPreservesEditorContextAndDoesNotRequestFocusMovement() throws {
        let asset = fixtureAsset(name: "Marked video", duration: 4)
        var project = TrimatoProject()
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let segments = [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 1), duration: ProjectTime(seconds: 2)))]
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id), segments: segments)
        let clipID = try #require(context.place(.append, onTrack: nil))
        #expect(controller.project.timelineClip(id: clipID)?.segments == segments)
        #expect(context.editSelection == .asset(asset.id))
        #expect(context.segments == segments)
        #expect(controller.editorFocusRestoreRequest == 0)
        #expect(controller.timelineFocusRestoreRequest == 0)
        #expect(controller.timelineListFocusRestoreRequest == 0)
        #expect(PlacementAction.append.confirmation == "Clip appended")
    }

    @Test func clipEditorReturnUsesOpenedClipInsteadOfPlayheadClip() {
        let asset = fixtureAsset(name: "Return fixture", duration: 4)
        let first = TimelineClip(assetID: asset.id, name: "First", segments: asset.sourceEdit, timelineStart: .zero)
        let opened = TimelineClip(assetID: asset.id, name: "Opened", segments: asset.sourceEdit, timelineStart: ProjectTime(seconds: 4))
        let track = TimelineTrack(name: "Video", kind: .video, role: .primaryVideo, clips: [first, opened])
        let other = TimelineTrack(name: "Other", kind: .audio, role: .additional, clips: [])
        var project = TrimatoProject()
        project.media = [asset]
        project.tracks = [track, other]
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.activeTimelineTrackID = other.id
        controller.selection = .timelineClip(first.id)
        controller.restoreTimelineClipAfterEditing(id: opened.id)
        #expect(controller.activeTimelineTrackID == track.id)
        #expect(controller.timelineFocusRestoreTarget == .clip(opened.id))
        #expect(controller.selection == .timelineClip(opened.id))
        #expect(controller.timelinePlayhead == .zero)
        #expect(controller.timelineFocusRestoreRequest == 1)
        #expect(controller.timelineListFocusRestoreRequest == 0)

        // A deleted origin must not silently redirect to the current/first clip.
        controller.restoreTimelineClipAfterEditing(id: UUID())
        #expect(controller.timelineFocusRestoreRequest == 1)
        #expect(controller.timelineFocusRestoreTarget == .clip(opened.id))
    }

	@Test func editorPaneCommandTargetsOnlyTheMissingDestination() {
		for voiceOver in [false, true] {
			for keyboardHere in [false, true] {
				for voiceOverHere in [false, true] {
					let request = EditorAccessibilityFocusScope.needsVoiceOverDestination(
						voiceOverEnabled: voiceOver, keyboardAtDestination: keyboardHere,
						voiceOverAtDestination: voiceOverHere)
					#expect(request == (voiceOver && keyboardHere && !voiceOverHere))
				}
			}
		}
	}

    @Test func editorCommandScopeUsesVoiceOverControlFocusInsteadOfStaleKeyboardFocus() {
        #expect(EditorAccessibilityFocusScope.resolveInputFocus(
            voiceOverEnabled: true,
            voiceOverContainsFocus: true,
            keyboardContainsFocus: false
        ))
        #expect(!EditorAccessibilityFocusScope.resolveInputFocus(
            voiceOverEnabled: true,
            voiceOverContainsFocus: false,
            keyboardContainsFocus: true
        ))
        #expect(EditorAccessibilityFocusScope.resolveInputFocus(
            voiceOverEnabled: false,
            voiceOverContainsFocus: false,
            keyboardContainsFocus: true
        ))
    }

    @Test func initialPreparationBlocksAProjectUntilPreparationFinishes() {
        let viewModel = ProjectPlayerViewModel(awaitingInitialPreparation: true)
        #expect(viewModel.isInitialPreparationPending)
        #expect(viewModel.preparationProgress == 0)

        viewModel.prepare(project: TrimatoProject(), mediaURLs: [:])

        #expect(!viewModel.isInitialPreparationPending)
        #expect(viewModel.preparationProgress == nil)
        #expect(!viewModel.canControlPlayback)
    }

    @Test func workspaceCommandsBecomeAvailableWhenInitialPreparationFinishes() async {
        let player = ProjectPlayerViewModel(awaitingInitialPreparation: true)
        let controller = ProjectController(document: ProjectDocument(project: TrimatoProject()))
        controller.installProjectPlayer(player)
        let commands = WorkspaceCommandState(notifications: NotificationCenter(),
            acceptsCommands: { !$0.isPreparingProject })
        commands.register(controller,
            windowChanges: player.$isInitialPreparationPending.map { _ in () }.eraseToAnyPublisher())
        await commands.pendingRefresh?.value
        #expect(controller.isPreparingProject)
        #expect(commands.controller == nil)

        player.prepare(project: controller.project, mediaURLs: [:])
        await commands.pendingRefresh?.value
        #expect(!controller.isPreparingProject)
        #expect(commands.controller === controller)
        commands.unregister(controller)
        await commands.pendingRefresh?.value
        #expect(commands.controller == nil)
    }

    @Test func requestedPreparationDefersPublishedChangesUntilAfterTheViewUpdate() async throws {
        let viewModel = ProjectPlayerViewModel(awaitingInitialPreparation: true)

        viewModel.requestPreparation(project: TrimatoProject(), mediaURLs: [:])

        #expect(viewModel.isInitialPreparationPending)
        #expect(viewModel.preparationProgress == 0)

        for _ in 0..<100 where viewModel.isInitialPreparationPending {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!viewModel.isInitialPreparationPending)
        #expect(viewModel.preparationProgress == nil)
    }

    @Test func editorFocusRestoreIsRequestedOnlyWhenNativeFocusDidNotReturn() {
        let controller = ProjectController(document: ProjectDocument(project: TrimatoProject()))
        controller.installEditorAccessibilityFocusProvider { true }
        controller.requestEditorFocusRestoreIfNeeded()
        #expect(controller.editorFocusRestoreRequest == 0)

        controller.installEditorAccessibilityFocusProvider { false }
        controller.requestEditorFocusRestoreIfNeeded()
        #expect(controller.editorFocusRestoreRequest == 1)
    }

    @Test func absoluteTrackArrowsWorkWithoutPickupAndPreserveVoiceOverNavigation() throws {
        for key: UInt16 in [123, 124, 125, 126] {
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [], isMoving: false, allowsNudging: true) == (key == 123 || key == 126 ? .earlier : .later))
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [.control, .option], isMoving: false, allowsNudging: true) == nil)
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [], isMoving: false, allowsNudging: false) == nil)
        }
        let clip = TimelineElementSelection.clip(UUID())
        let coordinator = TimelineKeyboardBridge.Coordinator()
        var actions: [TimelineKeyAction] = []
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: clip, keyboardSelection: .clip(UUID()), movingClipID: nil, allowsNudging: { $0 == clip }) { action, target in
            #expect(target == clip)
            actions.append(action)
        }
        let arrow = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        #expect(coordinator.handleKey(arrow, voiceOver: true, editingText: false, currentAccessibilityFocus: clip) == nil)
        #expect(actions == [.later])
    }

    @Test func staleTimelineSelectionDoesNotConsumeEditorSpace() throws {
        let clip = TimelineElementSelection.clip(UUID())
        let coordinator = TimelineKeyboardBridge.Coordinator()
        var actions: [TimelineKeyAction] = []
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: clip, keyboardSelection: clip, movingClipID: nil) { action, _ in actions.append(action) }
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        #expect(coordinator.handleKey(space, voiceOver: true, editingText: false, currentAccessibilityFocus: nil) === space)
        #expect(actions.isEmpty)
        #expect(EditorAccessibilityFocusScope.resolveInputFocus(voiceOverEnabled: true, voiceOverContainsFocus: true, keyboardContainsFocus: false))
        #expect(coordinator.handleKey(space, voiceOver: true, editingText: false, currentAccessibilityFocus: clip) == nil)
        #expect(actions == [.toggleMovement])
    }

    @Test func timelineRoutingDefersToTextEditingBeforeVoiceOverOrMouseSelection() {
        let voiceOverRow = TimelineElementSelection.clip(UUID())
        let keyboardRow = TimelineElementSelection.clip(UUID())
        #expect(TimelineKeyAction.target(voiceOver: true, accessibilityFocus: voiceOverRow, keyboardFocus: keyboardRow, editingText: true) == nil)
        #expect(TimelineKeyAction.target(voiceOver: true, accessibilityFocus: voiceOverRow, keyboardFocus: keyboardRow, editingText: false) == voiceOverRow)
        for voiceOver in [false, true] {
            #expect(TimelineKeyAction.target(voiceOver: voiceOver, accessibilityFocus: voiceOverRow,
                keyboardFocus: keyboardRow, editingText: true, mouseFocus: voiceOverRow) == nil)
        }
        #expect(TimelineKeyAction.target(voiceOver: true, accessibilityFocus: nil, keyboardFocus: keyboardRow, editingText: false) == nil)
        #expect(TimelineKeyAction.target(voiceOver: false, accessibilityFocus: voiceOverRow, keyboardFocus: keyboardRow, editingText: true) == nil)
        #expect(TimelineKeyAction.target(voiceOver: false, accessibilityFocus: voiceOverRow, keyboardFocus: keyboardRow, editingText: false) == keyboardRow)
    }

    @Test func positionsAreSpokenOnlyForThePickedUpClip() {
        #expect(TimelineAccessibility.clipValue(isCurrent: false, isSelected: false).isEmpty)
        #expect(TimelineAccessibility.clipValue(isCurrent: true, isSelected: false) == "Current clip")
        #expect(TimelineAccessibility.clipValue(isCurrent: false, isSelected: true) == "Selected")
    }

    @Test func nativeMouseHoldArrowAndReleaseUseTheSameMovementSession() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        let anchor = TimelineCollectionButton(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        let clip = TimelineElementSelection.clip(UUID())
        anchor.configure(model: TimelineCollectionItemModel(selection: clip, title: "Clip",
            subtitle: nil, accessibilityValue: "", accessibilityHint: "", isSelected: false, isTransition: false),
            nativeFocus: nil, activate: { _ in }, focus: { _ in }, menu: { _ in NSMenu() })
        try #require(window.contentView).addSubview(anchor)
        let coordinator = TimelineKeyboardBridge.Coordinator()
        var actions: [TimelineKeyAction] = []
        coordinator.bridge = TimelineKeyboardBridge(accessibilitySelection: clip, keyboardSelection: nil, movingClipID: nil) { action, target in
            #expect(target == clip)
            actions.append(action)
        }
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 10, y: 20), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        #expect(coordinator.handleMouse(try mouse(.leftMouseDown), in: window) == nil)
        let arrow = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        #expect(coordinator.handleKey(arrow, voiceOver: true, editingText: false, currentAccessibilityFocus: clip) == nil)
        #expect(coordinator.handleMouse(try mouse(.leftMouseUp), in: window) == nil)
        #expect(actions == [.beginMovement, .later, .finishMovement])
        actions.removeAll()
        #expect(coordinator.handleMouse(try mouse(.leftMouseDown), in: window) == nil)
        #expect(coordinator.handleMouse(try mouse(.leftMouseUp), in: window) == nil)
        #expect(actions == [.openEditor])
        try await Task.sleep(for: .milliseconds(180))
        #expect(actions == [.openEditor])
        actions.removeAll()
        #expect(coordinator.handleMouse(try mouse(.leftMouseDown), in: window) == nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(actions == [.beginMovement])
        #expect(coordinator.handleMouse(try mouse(.leftMouseUp), in: window) == nil)
        #expect(actions == [.beginMovement, .finishMovement])
    }

    @Test func timelineKeysRespectMovementModeAndVoiceOverModifiers() {
        #expect(TimelineKeyAction.resolve(keyCode: 49, modifiers: [], isMoving: false) == .toggleMovement)
        #expect(TimelineKeyAction.resolve(keyCode: 36, modifiers: [], isMoving: false) == .openEditor)
        #expect(TimelineKeyAction.resolve(keyCode: 76, modifiers: [], isMoving: true) == .openEditor)
        for key: UInt16 in [123, 126] {
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [], isMoving: true) == .earlier)
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [], isMoving: false) == nil)
        }
        for key: UInt16 in [124, 125] {
            #expect(TimelineKeyAction.resolve(keyCode: key, modifiers: [], isMoving: true) == .later)
        }
        #expect(TimelineKeyAction.resolve(keyCode: 49, modifiers: [.control, .option], isMoving: true) == nil)
        #expect(TimelineKeyAction.resolve(keyCode: 124, modifiers: [.control, .option], isMoving: true) == nil)
        #expect(TimelineKeyAction.resolve(keyCode: 9, modifiers: [.command, .option], isMoving: false) == .moveAfter)
        #expect(TimelineKeyAction.resolve(keyCode: 53, modifiers: [], isMoving: false) == nil)
        #expect(TimelineKeyAction.resolve(keyCode: 51, modifiers: [], isMoving: false) == .delete)
        #expect(TimelineKeyAction.resolve(keyCode: 117, modifiers: [], isMoving: false) == .delete)
        #expect(TimelineKeyAction.resolve(keyCode: 51, modifiers: [.command], isMoving: false) == nil)
    }

    @Test func editorKeyboardRoutingRecognizesTrackSelectionAndAbsolutePositioning() {
        #expect(ProjectPlayerViewModel.trackSelectionOffset(
            keyCode: 126,
            commandAndOptionOnly: true
        ) == -1)
        #expect(ProjectPlayerViewModel.trackSelectionOffset(
            keyCode: 125,
            commandAndOptionOnly: true
        ) == 1)
        #expect(ProjectPlayerViewModel.trackSelectionOffset(
            keyCode: 125,
            commandAndOptionOnly: false
        ) == nil)
        #expect(ProjectPlayerViewModel.absolutePositioningEdge(
            character: "[",
            unmodified: true
        ) == .head)
        #expect(ProjectPlayerViewModel.absolutePositioningEdge(
            character: "]",
            unmodified: true
        ) == .tail)
        #expect(ProjectPlayerViewModel.absolutePositioningEdge(
            character: "]",
            unmodified: false
        ) == nil)
        #expect(ProjectPlayerViewModel.trimEdge(
            character: "[",
            commandOnly: true
        ) == .head)
        #expect(ProjectPlayerViewModel.trimEdge(
            character: "]",
            commandOnly: true
        ) == .tail)
        #expect(ProjectPlayerViewModel.trimEdge(
            character: "[",
            commandOnly: false
        ) == nil)
    }

    @Test func editorContainsItsCommandsWhilePlaybackIsPreparing() {
        #expect(ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 49,
            character: " ",
            modifiers: []
        ))
        #expect(ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 8,
            character: "c",
            modifiers: []
        ))
        #expect(!ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 34,
            character: "i",
            modifiers: [.command, .shift]
        ))
    }

    @Test func generatorIsAnEditorCommandOnlyForAPlainKeyPress() {
        #expect(ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 5,
            character: "g",
            modifiers: []
        ))
        #expect(!ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 5,
            character: "g",
            modifiers: [.command]
        ))
        #expect(!ProjectPlayerViewModel.recognizesEditorKeyboardCommand(
            type: .keyDown,
            keyCode: 5,
            character: "G",
            modifiers: [.shift]
        ))
    }

    @Test func projectSourceFocusRequestsRetainTheirTargetAndAdvance() {
        let project = TrimatoProject()
        let controller = ProjectController(document: ProjectDocument(project: project))

        #expect(controller.projectSourceFocusRequest.revision == 0)
        controller.requestProjectSourceFocus(to: .timeline(project.id))
        #expect(controller.projectSourceFocusRequest.target == .timeline(project.id))
        #expect(controller.projectSourceFocusRequest.revision == 1)
    }

    @Test func projectPlayheadSliderUsesOneFrameAsItsNativeAdjustmentStep() {
        #expect(abs(ProjectPlayerViewModel.playbackFractionStep(
            duration: ProjectTime(seconds: 10),
            frameRate: 25
        ) - 0.004) < 0.000_001)
        #expect(ProjectPlayerViewModel.playbackFractionStep(
            duration: .zero,
            frameRate: 25
        ) == 1)
    }

    @Test func preparedEditorControlsRemainAvailableDuringBackgroundPreviewRebuilds() {
        #expect(ProjectPlayerViewModel.canControlPlayback(
            hasPreparedItem: true,
            isPreparing: true
        ))
        #expect(ProjectPlayerViewModel.canControlPlayback(
            hasPreparedItem: true,
            isPreparing: false
        ))
        #expect(!ProjectPlayerViewModel.canControlPlayback(
            hasPreparedItem: false,
            isPreparing: true
        ))
    }

    @Test func playerPublishesItsPlayheadWithoutASwiftUIFeedbackLoop() {
        let controller = ProjectController(document: ProjectDocument(project: TrimatoProject()))
        let viewModel = ProjectPlayerViewModel()
        controller.installProjectPlayer(viewModel)

        viewModel.stageInsertionPlayhead(ProjectTime(seconds: 3), duration: ProjectTime(seconds: 10))

        #expect(controller.timelinePlayhead == ProjectTime(seconds: 3))
    }

    @Test func captionPlaybackWaitsForItsInPointAndStopsAtItsOutPoint() async throws {
        var definition = GeneratorDefinition()
        definition.kind = .black
        definition.width = 320
        definition.height = 180
        definition.duration = ProjectTime(seconds: 2)
        definition.frameRate = 30
        let asset = definition.assetRecord()
        var project = TrimatoProject(name: "Caption playback")
        project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 30)
        project.media = [asset]
        _ = try project.append(asset: asset)
        let viewModel = ProjectPlayerViewModel()
        var reportedTimes: [ProjectTime] = []
        viewModel.onPlayheadChange { reportedTimes.append($0) }
        viewModel.prepare(project: project, mediaURLs: [:])
        await waitForPreviewPreparation(viewModel)
        try #require(viewModel.canControlPlayback)
        reportedTimes.removeAll()

        let range = ProjectTimeRange(
            start: ProjectTime(seconds: 0.5),
            duration: ProjectTime(seconds: 0.5)
        )
        viewModel.playCaptionRange(range)
        for _ in 0..<100 where !viewModel.isPlaying {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.isPlaying)
        #expect(reportedTimes.contains(range.start))
        for _ in 0..<150 where viewModel.isPlaying {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!viewModel.isPlaying)
        #expect(viewModel.currentTime == range.end)

        viewModel.togglePlayback()
        for _ in 0..<100 where !viewModel.isPlaying {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(viewModel.isPlaying)
        #expect(ProjectTime(viewModel.player.currentTime()) >= range.end)
        viewModel.togglePlayback()
    }

    @Test func editNavigationUsesOnlyTheSelectedTrackBoundaries() throws {
        let firstAsset = fixtureAsset(name: "Interview", duration: 5)
        let secondAsset = fixtureAsset(name: "Closing", duration: 5)
        var musicAsset = fixtureAsset(name: "Music", duration: 4)
        musicAsset.naturalWidth = nil
        musicAsset.naturalHeight = nil
        var project = TrimatoProject(name: "Playback")
        project.media = [firstAsset, secondAsset, musicAsset]
        _ = try project.append(asset: firstAsset)
        let videoTrackID = try #require(project.tracks.first { $0.role == .primaryVideo }?.id)
        _ = try project.append(asset: secondAsset, toTrack: videoTrackID)
        let audioTrackID = project.createTrack(kind: .audio, name: "Music")
        _ = try project.append(asset: musicAsset, toTrack: audioTrackID)

        let videoPoints = ProjectPlayerViewModel.editPoints(in: project, trackID: videoTrackID).map(\.time)
        let audioPoints = ProjectPlayerViewModel.editPoints(in: project, trackID: audioTrackID).map(\.time)

        #expect(videoPoints == [0, 5, 10].map { ProjectTime(seconds: Double($0)) })
        #expect(audioPoints == [0, 4, 10].map { ProjectTime(seconds: Double($0)) })
    }

    @Test func emptyProjectHasOnePlaybackBoundary() {
        #expect(ProjectPlayerViewModel.editPoints(in: TrimatoProject()).map(\.time) == [.zero])
    }

    @Test func editNavigationRetainsVideoAndAudioBoundaryTypes() throws {
        var video = fixtureAsset(name: "Picture", duration: 5)
        video.hasAudio = false
        var music = fixtureAsset(name: "Music", duration: 3)
        music.naturalWidth = nil
        music.naturalHeight = nil
        var project = TrimatoProject(name: "Typed edit points")
        project.media = [video, music]
        _ = try project.append(asset: video)
        let musicTrackID = project.createTrack(kind: .audio, name: "Music")
        _ = try project.append(asset: music, toTrack: musicTrackID)

        let videoTrackID = try #require(project.tracks.first { $0.role == .primaryVideo }?.id)
        let videoPoints = ProjectPlayerViewModel.editPoints(in: project, trackID: videoTrackID)
        let audioPoints = ProjectPlayerViewModel.editPoints(in: project, trackID: musicTrackID)

        let videoStart = try #require(videoPoints.first { $0.time == .zero })
        #expect(videoStart.spokenName == "Video edit point: Picture")
        let audioEnd = try #require(audioPoints.first { $0.time == ProjectTime(seconds: 3) })
        #expect(audioEnd.spokenName == "Audio edit point: Music")
        let videoEnd = try #require(videoPoints.first { $0.time == ProjectTime(seconds: 5) })
        #expect(videoEnd.spokenName == "Video edit point: Picture")
    }

    @Test func editNavigationOmitsAnAdditionalClipsHiddenNegativeBoundary() throws {
        var music = fixtureAsset(name: "Music", duration: 60)
        music.naturalWidth = nil
        music.naturalHeight = nil
        var project = TrimatoProject(name: "Negative positioning")
        project.media = [music]
        let trackID = project.createTrack(kind: .audio, name: "Music")
        let clipID = try project.append(asset: music, toTrack: trackID)
        try project.positionAdditionalTrackClip(
            id: clipID,
            edge: .tail,
            at: ProjectTime(seconds: 15)
        )

        let points = ProjectPlayerViewModel.editPoints(in: project, trackID: trackID)

        #expect(points.allSatisfy { $0.time >= .zero })
        #expect(!points.contains { $0.time == ProjectTime(seconds: -45) })
        #expect(points.contains { $0.time == ProjectTime(seconds: 15) && $0.hasAudio })
    }

    @Test func captionTrackNavigationUsesOnlyCueStartsAndIncludesCaptionText() throws {
        var project = TrimatoProject(name: "Captions")
        let trackID = project.createTrack(kind: .captions, name: "Captions")
        let first = CaptionCue(
            start: ProjectTime(seconds: 1),
            end: ProjectTime(seconds: 3),
            text: "First caption"
        )
        let second = CaptionCue(
            start: ProjectTime(seconds: 3),
            end: ProjectTime(seconds: 5),
            text: "Second caption"
        )
        try project.addCaptionCues([first, second])

        let points = ProjectPlayerViewModel.editPoints(in: project, trackID: trackID)

        #expect(points.map(\.time) == [0, 1, 3, 5].map { ProjectTime(seconds: Double($0)) })
        #expect(points.first { $0.time == ProjectTime(seconds: 1) }?.spokenName == "Caption: First caption")
        #expect(points.first { $0.time == ProjectTime(seconds: 3) }?.spokenName == "Caption: Second caption")
        #expect(points.first { $0.time == ProjectTime(seconds: 5) }?.spokenName == "Edit point")
    }

    @Test func videoEndIgnoresLongerLayeredAudioTracks() throws {
        let video = fixtureAsset(name: "Picture", duration: 14.408)
        var music = fixtureAsset(name: "Music", duration: 59.647)
        music.naturalWidth = nil
        music.naturalHeight = nil
        var project = TrimatoProject()
        project.media = [video, music]
        _ = try project.append(asset: video)
        let musicTrackID = project.createTrack(kind: .audio, name: "Musica")
        _ = try project.append(asset: music, toTrack: musicTrackID)

        #expect(ProjectPlayerViewModel.videoEnd(in: project) == ProjectTime(seconds: 14.408))
        #expect(project.duration == ProjectTime(seconds: 59.647))
    }

    @Test func accessibilityTimecodeUsesSpokenTimeComponents() {
        let label = ProjectPlayerViewModel.accessibilityTimeLabel(
            time: ProjectTime(seconds: 3_661.042),
            showingFrames: false,
            frameRate: 30
        )

        #expect(label == "1 hour, 1 minute, 1 second, 42 milliseconds")
    }

    @Test func frameDisplayUsesTheProjectFrameRate() {
        let label = ProjectPlayerViewModel.accessibilityTimeLabel(
            time: ProjectTime(seconds: 1.5),
            showingFrames: true,
            frameRate: 30
        )

        #expect(label == "Frame 45")
    }

    @Test func editNavigationCalloutReplacesTheCompetingPlainTimecodeValue() {
        let callout = "Video edit point, 5 seconds"

        #expect(ProjectPlayerViewModel.accessibilityTimeValue(
            time: ProjectTime(seconds: 5),
            showingFrames: false,
            frameRate: 30,
            navigationCallout: callout
        ) == callout)
        #expect(ProjectPlayerViewModel.accessibilityTimeValue(
            time: ProjectTime(seconds: 5),
            showingFrames: false,
            frameRate: 30,
            navigationCallout: nil
        ) == "5 seconds")
    }

    @Test func stoppedPlayheadValueUsesCurrentTimeInsteadOfAPercentage() {
        let time = ProjectTime(seconds: 3.4)

        #expect(ProjectPlayerViewModel.accessibilityTimecodeValue(
            time: time,
            frameRate: 30,
            verbosity: .short,
            navigationCallout: nil
        ) == "3 seconds, 400 milliseconds")
        #expect(ProjectPlayerViewModel.accessibilityTimecodeValue(
            time: ProjectTime(seconds: 4.2),
            frameRate: 30,
            verbosity: .short,
            navigationCallout: nil
        ) == "4 seconds, 200 milliseconds")
    }

    @Test func frameSteppingUsesTheProjectRateAndStopsAtProjectBoundaries() {
        let duration = ProjectTime(seconds: 10)

        #expect(ProjectPlayerViewModel.frameStepDestination(
            current: ProjectTime(seconds: 1),
            duration: duration,
            frameRate: 25,
            forward: true
        ) == ProjectTime(seconds: 1.04))
        #expect(ProjectPlayerViewModel.frameStepDestination(
            current: .zero,
            duration: duration,
            frameRate: 25,
            forward: false
        ) == .zero)
        #expect(ProjectPlayerViewModel.frameStepDestination(
            current: duration,
            duration: duration,
            frameRate: 25,
            forward: true
        ) == duration)
    }

    @Test func validProjectMarkersCreateAnExportRange() {
        let range = ProjectPlayerViewModel.validExportRange(
            inMarker: ProjectTime(seconds: 2),
            outMarker: ProjectTime(seconds: 7)
        )

        #expect(range == ProjectTimeRange(
            start: ProjectTime(seconds: 2),
            duration: ProjectTime(seconds: 5)
        ))
        #expect(ProjectPlayerViewModel.validExportRange(
            inMarker: ProjectTime(seconds: 7),
            outMarker: ProjectTime(seconds: 2)
        ) == nil)
    }

    @Test @MainActor func nonemptyProjectCanExportBeforePreviewIsPrepared() throws {
        let asset = fixtureAsset(name: "Interview", duration: 10)
        var project = TrimatoProject(name: "Immediate Export")
        project.media = [asset]
        _ = try project.append(asset: asset)

        let controller = ProjectController(document: ProjectDocument(project: project))

        #expect(controller.canExportProject)
    }

    @Test @MainActor func emptyProjectCannotExportBeforePreviewIsPrepared() {
        let controller = ProjectController(
            document: ProjectDocument(project: TrimatoProject(name: "Empty"))
        )

        #expect(!controller.canExportProject)
    }

    @Test @MainActor func transitionApplicationUsesThePrimaryVideoName() {
        let controller = ProjectController(document: ProjectDocument())
        let audio = TimelineTransition(
            trackID: UUID(),
            edge: .between,
            kind: .audio(.crossFade),
            duration: ProjectTime(seconds: 1),
            leadingClipID: UUID(),
            trailingClipID: UUID()
        )
        let video = TimelineTransition(
            trackID: UUID(),
            edge: .between,
            kind: .video(.crossDissolve),
            duration: ProjectTime(seconds: 1),
            leadingClipID: UUID(),
            trailingClipID: UUID()
        )

        controller.beginApplyingTransitions([audio, video])
        #expect(controller.applyingTransitionName == "Cross Dissolve")
        #expect(controller.applyingTransitionProgress == 0)

        controller.finishApplyingTransition()
        #expect(controller.applyingTransitionName == nil)
        #expect(controller.applyingTransitionProgress == nil)
    }

    @Test func projectNavigationAnnouncementsIdentifyTheDestinationConcisely() {
        let duration = ProjectTime(seconds: 10)
        let inMarker = ProjectTime(seconds: 2)
        let outMarker = ProjectTime(seconds: 8)

        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: .zero,
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30
        ) == "Start, 0 seconds")
        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: inMarker,
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30
        ) == "In, 2 seconds")
        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: ProjectTime(seconds: 5),
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30,
            editPoint: ProjectEditPoint(
                time: ProjectTime(seconds: 5),
                hasVideo: true,
                hasAudio: true
            )
        ) == "Video and audio edit point, 5 seconds")
        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: outMarker,
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30
        ) == "Out, 8 seconds")
        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: duration,
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30
        ) == "End, 10 seconds")
        #expect(ProjectPlayerViewModel.navigationAnnouncement(
            destination: ProjectTime(seconds: 5),
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: 30,
            editPoint: ProjectEditPoint(
                time: ProjectTime(seconds: 5),
                hasVideo: false,
                hasAudio: false,
                captionText: "Fresh coffee is ready."
            ),
            includeTimecode: false
        ) == "Caption: Fresh coffee is ready.")
    }

    @Test func projectPreviewFailuresRetainTheUnderlyingMediaReason() {
        let underlying = NSError(
            domain: "AVFoundationErrorDomain",
            code: -12780,
            userInfo: [NSLocalizedDescriptionKey: "An unknown media error occurred (-12780)"]
        )
        let outer = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )

        let message = ProjectPlayerViewModel.previewFailureMessage(for: outer)

        #expect(message.contains("An unknown media error occurred (-12780)"))
    }

    @Test @MainActor func playheadResolutionFindsOnlyTheClipWhoseInteriorContainsTheTime() {
        let first = fixtureAsset(name: "Interview", duration: 5)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject(name: "Resolution")
        project.media = [first, second]
        project.primaryTimeline = [
            TimelineClip(assetID: first.id, name: first.name, segments: first.sourceEdit),
            TimelineClip(assetID: second.id, name: second.name, segments: second.sourceEdit),
        ]
        let controller = ProjectController(document: ProjectDocument(project: project))

        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 2))?.id == project.primaryTimeline[0].id)
        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 7))?.id == project.primaryTimeline[1].id)
        #expect(controller.primaryTimelineClip(at: .zero) == nil)
        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 5)) == nil)
        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 10)) == nil)
    }

    @Test @MainActor func bladeSplitsTheClipAtThePlayheadWithoutTimelineSelection() {
        let interview = fixtureAsset(name: "Interview", duration: 10)
        var project = TrimatoProject(name: "Blade")
        project.media = [interview]
        project.primaryTimeline = [
            TimelineClip(assetID: interview.id, name: interview.name, segments: interview.sourceEdit)
        ]
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.timelinePlayhead = ProjectTime(seconds: 4)

        controller.splitClipAtPlayhead()

        #expect(controller.project.primaryTimeline.map(\.duration) == [
            ProjectTime(seconds: 4),
            ProjectTime(seconds: 6),
        ])
        #expect(controller.selection == .project)
    }

    @Test @MainActor func bladeIgnoresAnUnrelatedTimelineSelection() {
        let first = fixtureAsset(name: "Interview", duration: 5)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject(name: "Independent Selection")
        project.media = [first, second]
        project.primaryTimeline = [
            TimelineClip(assetID: first.id, name: first.name, segments: first.sourceEdit),
            TimelineClip(assetID: second.id, name: second.name, segments: second.sourceEdit),
        ]
        let selectedID = project.primaryTimeline[1].id
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.selection = .timelineClip(selectedID)
        controller.timelinePlayhead = ProjectTime(seconds: 2)

        controller.splitClipAtPlayhead()

        #expect(controller.project.primaryTimeline.map(\.duration) == [
            ProjectTime(seconds: 2),
            ProjectTime(seconds: 3),
            ProjectTime(seconds: 5),
        ])
        #expect(controller.selection == .timelineClip(selectedID))
    }

    @Test @MainActor func bladeAtAnExistingEditPointLeavesTheTimelineUnchanged() {
        let first = fixtureAsset(name: "Interview", duration: 5)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject(name: "Boundary")
        project.media = [first, second]
        project.primaryTimeline = [
            TimelineClip(assetID: first.id, name: first.name, segments: first.sourceEdit),
            TimelineClip(assetID: second.id, name: second.name, segments: second.sourceEdit),
        ]
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.timelinePlayhead = ProjectTime(seconds: 5)

        controller.splitClipAtPlayhead()

        #expect(controller.project.primaryTimeline == project.primaryTimeline)
    }

    @Test @MainActor func quickTransitionRequestKeepsTheEditorSelectionContext() throws {
        let first = fixtureAsset(name: "Interview", duration: 5)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject(name: "Quick transition")
        project.media = [first, second]
        _ = try project.append(asset: first)
        _ = try project.append(asset: second)
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.selection = .project

        controller.requestQuickTransition(at: ProjectTime(seconds: 5), mode: .quickCross)

        #expect(controller.selection == .project)
        #expect(controller.transitionRequest?.mode == .quickCross)
        #expect(controller.transitionRequest?.clipID == controller.project.tracks.first?.sortedClips.first?.id)
    }

    @Test(arguments: [TimelineTrackKind.video, .audio])
    @MainActor func standardTransitionRequestUsesTheEditorPlayheadAtAnEditPoint(kind: TimelineTrackKind) throws {
        let first = fixtureAsset(name: "Interview", duration: 5)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject(name: "Editor transition")
        project.media = [first, second]
        _ = try project.append(asset: first)
        _ = try project.append(asset: second)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let track = try #require(project.tracks.first { $0.kind == kind })
        controller.activeTimelineTrackID = track.id
        controller.selection = .project

        controller.requestTransition(at: ProjectTime(seconds: 5))

        #expect(controller.selection == .project)
        #expect(controller.transitionRequest?.mode == .standard)
        #expect(controller.transitionRequest?.trackID == track.id)
        #expect(controller.transitionRequest?.clipID == track.sortedClips.last?.id)
        #expect(controller.transitionRequest?.edit == TransitionEdit(
            leadingClipID: try #require(track.sortedClips.first).id,
            trailingClipID: try #require(track.sortedClips.last).id))
        #expect(controller.transitionRequest?.availableEdits(in: project).count == 1)
        #expect(controller.transitionRequestReturnsToEditor)
    }

    @Test(arguments: [0.0, 2.0, 5.0])
    @MainActor func standardTransitionWithoutAdjoiningClipsHasNoAvailableEdit(seconds: Double) throws {
        let asset = fixtureAsset(name: "Single clip", duration: 5)
        var project = TrimatoProject(name: "Single clip transition")
        project.media = [asset]
        let clipID = try project.append(asset: asset)
        let controller = ProjectController(document: ProjectDocument(project: project))

        controller.requestTransition(at: ProjectTime(seconds: seconds))

        #expect(controller.transitionRequest?.clipID == clipID)
        #expect(controller.transitionRequest?.availableEdits(in: project).isEmpty == true)
    }

    @Test(arguments: [true, false], ["in", "out", "both"])
    func quickFadeAtACutUsesSeparateNamedClipsAndTheirLinkedAudio(video: Bool, choice: String) throws {
        var first = fixtureAsset(name: "Outgoing", duration: 5)
        var second = fixtureAsset(name: "Incoming", duration: 5)
        if !video {
            first.naturalWidth = nil; first.naturalHeight = nil
            second.naturalWidth = nil; second.naturalHeight = nil
        }
        var project = TrimatoProject()
        project.media = [first, second]
        _ = try project.append(asset: first)
        _ = try project.append(asset: second)
        let track = try #require(project.tracks.first { $0.kind == (video ? .video : .audio) })
        let outgoing = try #require(track.sortedClips.first)
        let incoming = try #require(track.sortedClips.last)
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.activeTimelineTrackID = track.id
        controller.selection = .timelineClip(outgoing.id)
        controller.timelinePlayhead = incoming.timelineStart
        controller.requestQuickTransition(at: incoming.timelineStart, mode: .quickFade)
        let request = try #require(controller.transitionRequest)

        #expect(request.fadeClip(for: .intro, in: project)?.id == incoming.id)
        #expect(request.fadeClip(for: .outro, in: project)?.id == outgoing.id)
        #expect(FadeTransitionLabels.control(edge: .intro,
            clipName: try #require(request.fadeClip(for: .intro, in: project)).displayName) == "Fade In \(incoming.displayName)")
        #expect(FadeTransitionLabels.control(edge: .outro,
            clipName: try #require(request.fadeClip(for: .outro, in: project)).displayName) == "Fade Out \(outgoing.displayName)")
        #expect(controller.selection == .timelineClip(outgoing.id))
        #expect(controller.timelinePlayhead == incoming.timelineStart)
        #expect(controller.transitionRequestReturnsToEditor)

        let fadeIn = choice == "out" ? nil : ProjectTime(seconds: 0.25)
        let fadeOut = choice == "in" ? nil : ProjectTime(seconds: 0.75)
        let fades = try #require(request.makeFades(in: project, fadeInDuration: fadeIn,
                                                  fadeOutDuration: fadeOut, includeAudio: true))
        let expectedEdges: [TimelineTransitionEdge] = choice == "both" ? [.intro, .outro]
            : [choice == "in" ? .intro : .outro]
        #expect(fades.count == expectedEdges.count * (video ? 2 : 1))
        for fade in fades {
            #expect(expectedEdges.contains(fade.edge))
            let target = fade.edge == .intro ? incoming : outgoing
            let expectedID = fade.trackID == track.id ? target.id : try #require(target.linkedClipID)
            #expect(fade.leadingClipID == (fade.edge == .outro ? expectedID : nil))
            #expect(fade.trailingClipID == (fade.edge == .intro ? expectedID : nil))
            #expect(fade.duration == (fade.edge == .intro ? fadeIn : fadeOut))
        }
        let withoutAudio = try #require(request.makeFades(in: project, fadeInDuration: fadeIn,
                                                         fadeOutDuration: fadeOut, includeAudio: false))
        #expect(withoutAudio.count == expectedEdges.count)
        let applied = try project.addTransitionBatch(fades)
        #expect(applied.count == fades.count)
        #expect(project.transitions.count == fades.count)
    }

    @Test(arguments: [true, false], [TransitionRequest.Mode.standard, .quickFade])
    func selectedClipFadesKeepBothEdgesOnThatClip(video: Bool, mode: TransitionRequest.Mode) throws {
        var asset = fixtureAsset(name: "Selected clip", duration: 5)
        if !video { asset.naturalWidth = nil; asset.naturalHeight = nil }
        var project = TrimatoProject()
        project.media = [asset]
        _ = try project.append(asset: asset)
        _ = try project.append(asset: asset)
        let track = try #require(project.tracks.first { $0.kind == (video ? .video : .audio) })
        let selected = try #require(track.sortedClips.last)
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.selection = .timelineClip(selected.id)
        controller.requestTransitionForSelection(mode: mode)
        let request = try #require(controller.transitionRequest)
        #expect(request.fadeOutClipID == nil)
        #expect(request.fadeClip(for: .intro, in: project)?.id == selected.id)
        #expect(request.fadeClip(for: .outro, in: project)?.id == selected.id)
        #expect(!controller.transitionRequestReturnsToEditor)
        let fades = try #require(request.makeFades(in: project, fadeInDuration: ProjectTime(seconds: 0.25),
            fadeOutDuration: ProjectTime(seconds: 0.75), includeAudio: false))
        #expect(fades.count == 2)
        #expect(fades.first?.trailingClipID == selected.id)
        #expect(fades.last?.leadingClipID == selected.id)
        _ = try project.addTransitionBatch(fades)
        #expect(FadeTransitionLabels.duration(edge: .intro) == "Fade In Duration in seconds")
        #expect(FadeTransitionLabels.duration(edge: .outro) == "Fade Out Duration in seconds")
    }

    @Test func quickFadeUsesTheActiveAdditionalTrackAndCustomClipNames() throws {
        let asset = fixtureAsset(name: "Source", duration: 5)
        var project = TrimatoProject()
        project.media = [asset]
        let unrelatedID = try project.append(asset: asset)
        _ = try project.append(asset: asset)
        let trackID = project.createTrack(kind: .video, name: "Titles")
        let outgoingID = try project.append(asset: asset, toTrack: trackID)
        let incomingID = try project.append(asset: asset, toTrack: trackID)
        let index = try #require(project.tracks.firstIndex { $0.id == trackID })
        project.tracks[index].clips[0].customName = "Opening title"
        project.tracks[index].clips[1].customName = "Closing title"
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.activeTimelineTrackID = trackID
        controller.selection = .timelineClip(unrelatedID)
        controller.requestQuickTransition(at: ProjectTime(seconds: 5), mode: .quickFade)
        let request = try #require(controller.transitionRequest)
        #expect(request.trackID == trackID)
        #expect(request.clipID == incomingID)
        #expect(request.fadeOutClipID == outgoingID)
        #expect(controller.selection == .timelineClip(unrelatedID))
        #expect(FadeTransitionLabels.control(edge: .intro,
            clipName: try #require(request.fadeClip(for: .intro, in: project)).displayName) == "Fade In Closing title")
        #expect(FadeTransitionLabels.control(edge: .outro,
            clipName: try #require(request.fadeClip(for: .outro, in: project)).displayName) == "Fade Out Opening title")
    }

    @Test func quickFadePreservesSingleClipBehaviorAwayFromASharedCut() throws {
        let asset = fixtureAsset(name: "Clip", duration: 5)
        var project = TrimatoProject()
        project.media = [asset]
        let firstID = try project.append(asset: asset)
        let lastID = try project.append(asset: asset)
        let controller = ProjectController(document: ProjectDocument(project: project))
        for (seconds, expectedID) in [(0.0, firstID), (2.0, firstID), (7.0, lastID), (10.0, lastID)] {
            controller.requestQuickTransition(at: ProjectTime(seconds: seconds), mode: .quickFade)
            let request = try #require(controller.transitionRequest)
            #expect(request.clipID == expectedID)
            #expect(request.fadeOutClipID == nil)
        }
        var staleRequest = TransitionRequest(trackID: try #require(controller.activeTimelineTrackID),
                                             clipID: lastID, mode: .quickFade)
        staleRequest.fadeOutClipID = UUID()
        #expect(staleRequest.makeFades(in: project, fadeInDuration: ProjectTime(seconds: 1),
            fadeOutDuration: ProjectTime(seconds: 1), includeAudio: true) == nil)
    }

    @Test @MainActor func quickTransitionAdditionDoesNotSelectTheTimelineTransition() throws {
        let asset = fixtureAsset(name: "Interview", duration: 5)
        var project = TrimatoProject(name: "Quick fade")
        project.media = [asset]
        let clipID = try project.append(asset: asset)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let trackID = try #require(controller.project.tracks.first { $0.kind == .video }?.id)
        let fade = TimelineTransition(
            trackID: trackID,
            edge: .outro,
            kind: .video(.fade),
            duration: ProjectTime(seconds: 1),
            leadingClipID: clipID,
            trailingClipID: nil
        )
        controller.selection = .project

        try controller.addTransitions([fade], selectAddedTransition: false)

        #expect(controller.selection == .project)
        #expect(controller.project.transition(id: fade.id) == fade)
    }

    @Test @MainActor func nonemptyProjectPreviewPreservesTheRequestedTimelineTime() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let mediaURL = directory.appendingPathComponent("preview.mov")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=red:size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "0.5", "-c:v", "mpeg4", "-c:a", "aac", mediaURL.path,
        ])

        var asset = fixtureAsset(name: "Preview", duration: 0.5)
        asset.originalPath = mediaURL.path
        var project = TrimatoProject(name: "Preview")
        project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 24)
        project.media = [asset]
        _ = try project.append(asset: asset)
        let viewModel = ProjectPlayerViewModel()

        let requestedTime = ProjectTime(seconds: 0.25)
        viewModel.prepare(
            project: project,
            mediaURLs: [asset.id: mediaURL],
            initialTime: requestedTime
        )
        await waitForPreviewPreparation(viewModel)

        #expect(!viewModel.isPreparing)
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.player.currentItem != nil)
        #expect(abs(viewModel.player.currentTime().seconds - requestedTime.seconds) < 0.01)
    }

    @Test func trimmedM4AWithGainBuildsAnAdditionalAudioTrackPreview() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let musicURL = directory.appendingPathComponent("music.m4a")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-y",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "1", "-c:a", "aac", musicURL.path,
        ])

        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 0.1),
            duration: ProjectTime(seconds: 0.7)
        ))
        var music = fixtureAsset(name: "Music", duration: 1)
        music.originalPath = musicURL.path
        music.naturalWidth = nil
        music.naturalHeight = nil
        music.frameRate = nil
        var project = TrimatoProject(name: "M4A preview")
        project.media = [music]
        let trackID = project.createTrack(kind: .audio, name: "Music")
        let clipID = try project.append(asset: music, segments: [segment], toTrack: trackID)
        try project.updateAudioSettings(
            clipID: clipID,
            settings: AudioClipSettings(gainDecibels: -9)
        )

        let result = try await ProjectCompositionBuilder.build(
            project: project,
            mediaURLs: [music.id: musicURL],
            purpose: .preview
        )
        defer { result.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

        #expect(result.temporaryMediaURLs.count == 1)
        let audioTracks = try await result.composition.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        #expect(abs((try await result.composition.load(.duration)).seconds - 0.7) < 0.02)
    }

    @Test @MainActor func crossDissolvePreviewRendersSourcesWithDifferentFrameRates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let leadingURL = directory.appendingPathComponent("leading.mov")
        let trailingURL = directory.appendingPathComponent("trailing.mov")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=red:size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "2", "-c:v", "mpeg4", "-c:a", "aac", leadingURL.path,
        ])
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=blue:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000",
            "-t", "2", "-c:v", "mpeg4", "-c:a", "aac", trailingURL.path,
        ])

        var leadingAsset = fixtureAsset(name: "Leading", duration: 2)
        leadingAsset.originalPath = leadingURL.path
        leadingAsset.frameRate = 24
        var trailingAsset = fixtureAsset(name: "Trailing", duration: 2)
        trailingAsset.originalPath = trailingURL.path
        trailingAsset.frameRate = 30
        var project = TrimatoProject(name: "Cross dissolve")
        project.format = ProjectFormat(mode: .custom, width: 640, height: 360, frameRate: 30)
        project.media = [leadingAsset, trailingAsset]
        let editedSegment = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 0.5),
            duration: ProjectTime(seconds: 1)
        ))]
        let leadingID = try project.append(asset: leadingAsset, segments: editedSegment)
        let trailingID = try project.append(asset: trailingAsset, segments: editedSegment)
        let videoTrack = try #require(project.tracks.first { $0.kind == .video })
        let leadingVideo = try #require(videoTrack.clips.first { $0.id == leadingID })
        let trailingVideo = try #require(videoTrack.clips.first { $0.id == trailingID })
        let audioTrack = try #require(project.tracks.first { $0.kind == .audio })
        let leadingAudioID = try #require(leadingVideo.linkedClipID)
        let trailingAudioID = try #require(trailingVideo.linkedClipID)
        let duration = ProjectTime(seconds: 0.5)
        try project.addTransition(TimelineTransition(
            trackID: videoTrack.id,
            edge: .between,
            kind: .video(.crossDissolve),
            duration: duration,
            leadingClipID: leadingVideo.id,
            trailingClipID: trailingVideo.id
        ))
        try project.addTransition(TimelineTransition(
            trackID: audioTrack.id,
            edge: .between,
            kind: .audio(.crossFade),
            duration: duration,
            leadingClipID: leadingAudioID,
            trailingClipID: trailingAudioID
        ))

        let result = try await ProjectCompositionBuilder.build(
            project: project,
            mediaURLs: [leadingAsset.id: leadingURL, trailingAsset.id: trailingURL],
            purpose: .preview
        )
        defer { result.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

        #expect(result.videoComposition != nil)
        #expect(result.temporaryMediaURLs.count >= 2)
        var renderedAudioDurations: [Double] = []
        for url in result.temporaryMediaURLs {
            let report = try await FFmpegMediaProbe.inspect(url: url)
            if report.videoStream == nil, report.hasAudio {
                renderedAudioDurations.append(report.duration)
            }
        }
        // Source-format intermediates can precede the transition render.
        #expect(renderedAudioDurations.contains { abs($0 - duration.seconds) < 0.02 })
        let audioTracks = try await result.composition.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count >= 2)
        var hasOverlappingTransitionTrack = false
        for track in audioTracks {
            for segment in try await track.load(.segments) where !segment.isEmpty {
                let range = segment.timeMapping.target
                if abs(range.start.seconds - 0.75) < 0.02 && abs(range.duration.seconds - 0.5) < 0.02 {
                    hasOverlappingTransitionTrack = true
                }
            }
        }
        #expect(hasOverlappingTransitionTrack)

        let viewModel = ProjectPlayerViewModel()
        var progressValues: [Double] = []
        try await viewModel.prepareTransitionPreview(
            project: project,
            mediaURLs: [leadingAsset.id: leadingURL, trailingAsset.id: trailingURL],
            initialTime: ProjectTime(seconds: 0.75),
            progress: { progressValues.append($0) }
        )

        #expect(viewModel.player.currentItem != nil)
        #expect(!viewModel.isPreparing)
        #expect(progressValues.last == 1)
    }

    @Test @MainActor func transitionPreviewUsesSeparatePlayerItemsForStagingAndCommit() {
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: 320, height: 180)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        let result = ProjectCompositionResult(
            composition: AVMutableComposition(),
            videoComposition: videoComposition,
            audioMix: AVMutableAudioMix(),
            temporaryMediaURLs: []
        )

        let stagedItem = ProjectPlayerViewModel.makeTransitionPreviewItem(from: result)
        let committedItem = ProjectPlayerViewModel.makeTransitionPreviewItem(from: result)

        #expect(stagedItem !== committedItem)
        #expect(stagedItem.videoComposition != nil)
        #expect(committedItem.videoComposition != nil)
        #expect(stagedItem.audioMix != nil)
        #expect(committedItem.audioMix != nil)
    }

    @Test func backgroundPreviewFailureWaitsForAnExplicitErrorRequest() async throws {
        let asset = fixtureAsset(name: "Unavailable", duration: 1)
        var project = TrimatoProject(name: "Background failure")
        project.media = [asset]
        _ = try project.append(asset: asset)
        let viewModel = ProjectPlayerViewModel()

        viewModel.prepare(project: project, mediaURLs: [:])
        await waitForPreviewPreparation(viewModel)
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.presentedPreviewFailure == nil)

        viewModel.showPreviewFailure()
        #expect(viewModel.presentedPreviewFailure?.message == viewModel.errorMessage)
        viewModel.dismissPreviewFailure()
        #expect(viewModel.presentedPreviewFailure == nil)

        // A second failed rebuild must also stay in the background.
        viewModel.prepare(project: project, mediaURLs: [:])
        await waitForPreviewPreparation(viewModel)
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.presentedPreviewFailure == nil)
    }

    @Test func explicitRetryPresentsItsFailureAndCloseKeepsTheErrorAvailable() async throws {
        let asset = fixtureAsset(name: "Missing recording", duration: 1)
        var project = TrimatoProject(name: "Retry failure")
        project.media = [asset]
        _ = try project.append(asset: asset)
        let model = ProjectPlayerViewModel()
        model.retryPreview(project: project, mediaURLs: [:], initialTime: .zero)
        for _ in 0..<100 where model.errorMessage == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.presentedPreviewFailure?.message == model.errorMessage)
        #expect(model.presentedPreviewFailure != nil)
        model.dismissPreviewFailure()
        #expect(model.errorMessage != nil)
        #expect(model.presentedPreviewFailure == nil)
        model.showPreviewFailure()
        #expect(model.presentedPreviewFailure != nil)
    }

    @Test @MainActor func emptyProjectSupersedesEarlierPreviewPreparation() async throws {
        let asset = fixtureAsset(name: "Unavailable", duration: 1)
        var project = TrimatoProject(name: "Superseded")
        project.media = [asset]
        _ = try project.append(asset: asset)
        let viewModel = ProjectPlayerViewModel()

        viewModel.prepare(project: project, mediaURLs: [:])
        viewModel.prepare(project: TrimatoProject(), mediaURLs: [:])
        try await Task.sleep(for: .milliseconds(100))

        #expect(!viewModel.isPreparing)
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.player.currentItem == nil)
    }

    @MainActor
    private func waitForPreviewPreparation(_ viewModel: ProjectPlayerViewModel) async {
        for _ in 0..<400 {
            if !viewModel.isPreparing { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Project preview did not finish preparing")
    }
}
