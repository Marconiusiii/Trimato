import AppKit
import Combine
import SwiftUI

struct EditorWorkspaceView: View {
    @AppStorage(AppPreferenceKey.preserveHDR) private var preserveHDR = true
    @Environment(\.openWindow) private var openWindow
	@Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.controlActiveState) private var windowActivity
    @StateObject private var controller: ProjectController
    @StateObject private var projectPlayer: ProjectPlayerViewModel
    @StateObject private var clipEditorWindows: ClipEditorWindowCoordinator
    @StateObject private var captionEditorWindows: CaptionEditorWindowCoordinator
    @StateObject private var projectWindowSaveCoordinator: ProjectWindowSaveCoordinator
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @State private var workspaceHeight: CGFloat = 900
    @State private var hasHandledInitialPreparation = false
    @State private var initialImportFocusRequest = 0
    @State private var pendingPreviewRecovery: PreviewRecovery?

    private enum PreviewRecovery { case retry, removeTransition(UUID) }
    @Namespace private var workspacePaneLinks

    init(document: ProjectDocument) {
        let controller = ProjectController(document: document, awaitingWorkspacePreparation: true)
        _controller = StateObject(wrappedValue: controller)
        _projectPlayer = StateObject(wrappedValue: ProjectPlayerViewModel(
            awaitingInitialPreparation: true
        ))
        _clipEditorWindows = StateObject(wrappedValue: ClipEditorWindowCoordinator(controller: controller))
        _captionEditorWindows = StateObject(wrappedValue: CaptionEditorWindowCoordinator(controller: controller))
        _projectWindowSaveCoordinator = StateObject(
            wrappedValue: ProjectWindowSaveCoordinator(projectDocument: document)
        )
    }

    private var workspaceLifecycle: some View {
        progressEditor
            .blocksEditingDuringQuit()
            .disabled(projectWindowSaveCoordinator.isResolvingClose)
            .background(EditorTheme.workspace)
            .background(ProjectWindowSaveBridge(saveCoordinator: projectWindowSaveCoordinator))
            .focusedSceneObject(controller.isPreparingProject ? nil : controller)
            .handlesTrimatoMediaOpening()
            .onAppear {
                controller.installSaveCoordinator(projectWindowSaveCoordinator)
                controller.installProjectPlayer(projectPlayer)
                WorkspaceCommandState.shared.register(controller,
                    windowChanges: projectWindowSaveCoordinator.objectWillChange
                        .merge(with: projectPlayer.$isInitialPreparationPending.map { _ in () },
                                    projectPlayer.$isPreparing.map { _ in () })
                        .eraseToAnyPublisher())
                projectWindowSaveCoordinator.onUndoManagerAvailable { [weak controller, weak projectPlayer] undoManager in
                    controller?.installUndoManager(undoManager)
					UndoAnnouncements.shared.registerProjectFeedback(for: undoManager, snapshot: { controller?.project }) { confirmation in
						guard let controller, let projectPlayer else { return false }
						return projectPlayer.prepareForUndoConfirmation(project: controller.project,
							mediaURLs: controller.resolvedMediaURLs(), initialTime: controller.timelinePlayhead,
							confirmation: confirmation)
					}
                }
                ExternalMediaOpenCoordinator.shared.register(
                    controller: controller,
                    openClipEditor: { [weak clipEditorWindows] selection in
                        clipEditorWindows?.open(selection)
                    }
                )
                ExternalMediaOpenCoordinator.shared.activate(controller: controller)
                projectWindowSaveCoordinator.onWindowBecameKey { [weak controller, weak clipEditorWindows, weak projectWindowSaveCoordinator] in
                    guard let controller else { return }
                    ExternalMediaOpenCoordinator.shared.activate(controller: controller)
                    clipEditorWindows?.restorePendingProjectFocus(in: projectWindowSaveCoordinator?.attachedWindow)
                }
                projectWindowSaveCoordinator.onLastProjectWindowWillClose {
                    openWindow(id: "project-launcher")
                }
                projectWindowSaveCoordinator.onWindowCloseRequested { [weak controller] in
                    controller?.closeProject()
                }
                controller.installCloseProjectAction { [weak controller, weak clipEditorWindows, weak projectWindowSaveCoordinator] completion in
                    guard let controller, let clipEditorWindows, let projectWindowSaveCoordinator else { completion(false); return }
                    clipEditorWindows.requestCloseAll { didClose in
                        guard didClose else { completion(false); return }
                        projectWindowSaveCoordinator.requestClose(edits: controller.quitEdits, completion: completion)
                    }
                }
                controller.installCaptionEditorActions(
                    open: { [weak captionEditorWindows] in captionEditorWindows?.openNew() },
                    close: { [weak captionEditorWindows] in captionEditorWindows?.close() }
                )
                requestProjectPreparation()
                NotificationCenter.default.post(name: .trimatoProjectDidOpen, object: nil)
            }
            .onChange(of: controller.project) { previous, project in
                if previous.withoutMarkers != project.withoutMarkers { projectPlayer.updateMix(project: project) }
                projectPlayer.selectEditPointTrack(controller.activeTimelineTrackID, in: project)
				let undoAlreadyRequestedPreview = projectPlayer.consumeUndoPreviewRequest(for: project)
                guard !controller.consumePreparedTransitionPreview(for: project),
                      !undoAlreadyRequestedPreview,
					previous.previewWithoutCaptionSources != project.previewWithoutCaptionSources else { return }
                requestProjectPreparation()
            }
            .onChange(of: preserveHDR) { _, _ in requestProjectPreparation() }
            .task(id: canFinishInitialPreparation) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                finishInitialPreparationIfPossible()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification),
                       NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))) { event in
                if let window = event.object as? NSWindow,
                   window !== projectWindowSaveCoordinator.attachedWindow { return }
                guard !hasHandledInitialPreparation || controller.openingEntry.pendingTarget != nil else { return }
                Task { @MainActor in
                    await Task.yield()
                    finishInitialPreparationIfPossible()
                    controller.refreshInitialWorkspaceEntry()
                }
            }
            .onChange(of: projectPlayer.isPreparing) { _, preparing in
                if !preparing { controller.refreshInitialWorkspaceEntry() }
            }
            .onChange(of: projectPlayer.isInitialPreparationPending) { _, pending in
                controller.recordWorkspaceReadiness("preparation-pending=\(pending)")
            }
    }

    var body: some View {
        workspaceLifecycle
            .onCommand(#selector(NSDocument.save(_:))) { controller.saveProjectDocument() }
            .onCommand(#selector(NSDocument.saveAs(_:))) { controller.saveProjectDocumentAs() }
            .focusedSceneValue(\.closeToolPane, controller.toolPane == nil ? nil : ToolPaneCloseAction(
                title: "Close \(controller.toolPane!.title)", action: controller.requestCloseToolPane))
            .onChange(of: controller.toolPane) { old, new in
                guard old != nil, new == nil else { return }
                Task { @MainActor in
                    await Task.yield()
                    guard controller.toolPane == nil else { return }
                    projectWindowSaveCoordinator.toolDraftDidClose()
                }
            }
			.sheet(item: $controller.captionConflict) { selection in
				CaptionConflictReview(controller: controller, sourceID: selection.id)
			}
			.task(id: controller.captionWatches) { [weak controller] in
				let watches = controller?.captionWatches ?? []
				await withTaskGroup(of: Void.self) { group in
					for watch in watches {
						group.addTask { [weak controller] in
							await watch.observe { [weak controller] update in
								controller?.receiveCaptionUpdate(update, watch: watch)
							}
						}
					}
				}
			}
            .sheet(item: $controller.editingMarker) { marker in
                MarkerEditorSheet(marker: marker, save: controller.saveMarker, cancel: { controller.editingMarker = nil })
            }
            .sheet(isPresented: $controller.isConfirmingToolClose, onDismiss: controller.finishToolCloseReview) {
                ToolPaneCloseConfirmation(controller: controller)
            }
            .onChange(of: projectWindowSaveCoordinator.isConfirmingClose, initial: true) { _, showing in
                if showing && projectWindowSaveCoordinator.isApplicationTerminating { openWindow(id: "quit-review") }
            }
            .sheet(isPresented: Binding(get: {
                projectWindowSaveCoordinator.isConfirmingClose && !projectWindowSaveCoordinator.isApplicationTerminating
            }, set: { projectWindowSaveCoordinator.isConfirmingClose = $0 }), onDismiss: {
                projectWindowSaveCoordinator.closeConfirmationDismissed()
            }) {
                ProjectCloseConfirmation(coordinator: projectWindowSaveCoordinator)
            }
            .onChange(of: controller.isShowingProjectSettings) { _, isShowing in
                if !isShowing { controller.requestEditorFocusRestore() }
            }
            .onChange(of: controller.captionFinalizationReport) { _, report in
                if let report { presentCaptionFinalizationReport(report) }
            }
			.onChange(of: controller.imageSequenceImportDraft?.id) { _, id in
				guard let id, let draft = controller.imageSequenceImportDraft else { return }
				draft.open { openWindow(id: ImageSequenceImportDraft.sceneID, value: id) }
			}
            .onDisappear {
				if let id = controller.imageSequenceImportDraft?.id {
					dismissWindow(id: ImageSequenceImportDraft.sceneID, value: id)
				}
				controller.cancelImageSequenceSetup()
				controller.cancelFreezeFrame()
                controller.cancelInitialWorkspaceEntry()
                controller.closeToolPaneImmediately()
                ExternalMediaOpenCoordinator.shared.unregister(controller: controller)
                WorkspaceCommandState.shared.unregister(controller)
            }
            .sheet(isPresented: Binding(
                get: { controller.isShowingProjectSettings },
                set: { if !$0 { controller.dismissProjectSettings() } }
            )) {
                ProjectCreationView(
                    initialProject: controller.project,
                    heading: "Project Settings",
                    finish: { values in
                        controller.updateProjectSettings(
                            name: values.name,
                            format: values.format,
                            targetDuration: values.targetDuration
                        )
                        controller.dismissProjectSettings()
                    },
                    primaryTitle: "Save Project Settings",
                    cancel: controller.dismissProjectSettings
                )
            }
            .sheet(item: $controller.folderRelinkSession) { session in
                FolderRelinkSheet(session: session) { controller.folderRelinkSession = nil }
            }
            .sheet(item: Binding(get: { controller.mediaFiles.prompt }, set: { _ in controller.mediaFiles.dismissPrompt() }), onDismiss: controller.mediaFiles.promptDismissed) { kind in
                ProjectMediaFilesPrompt(model: controller.mediaFiles, kind: kind)
            }
            .sheet(item: Binding(
                get: { projectPlayer.presentedPreviewFailure },
                set: { if $0 == nil { projectPlayer.dismissPreviewFailure() } }
            ), onDismiss: finishPreviewRecovery) { failure in
                ProjectPreviewFailureSheet(failure: failure, retry: {
                    pendingPreviewRecovery = .retry
                    projectPlayer.dismissPreviewFailure()
                }, removeTransition: { id in
                    pendingPreviewRecovery = .removeTransition(id)
                    projectPlayer.dismissPreviewFailure()
                }, dismiss: { projectPlayer.dismissPreviewFailure() })
            }
            .applicationMessage(controller.presentedError.map {
                ApplicationMessageDescriptor(title: $0.title, message: $0.message, initialFocus: $0.initialFocus)
            }) {
                controller.presentedError = nil
            }
            .applicationMessage(projectWindowSaveCoordinator.presentedError.map {
                ApplicationMessageDescriptor(title: $0.title, message: $0.message)
            }) {
                projectWindowSaveCoordinator.presentedError = nil
            }
    }

    private func presentCaptionFinalizationReport(_ report: CaptionFinalizationReport) {
        controller.dismissCaptionFinalizationReport()
        CaptionFinalizationWindowCoordinator.shared.present(
            report: report,
            parentWindow: projectWindowSaveCoordinator.attachedWindow,
            reveal: { [weak controller] cueID in
                controller?.revealCaptionFinalizationIssue(cueID)
            }
        )
    }

    private var progressEditor: some View {
        Group {
            if controller.canPresentWorkspace {
                editor
                    .onAppear {
                        // Native onAppear actions finish before the first rendered
                        // frame. Publish command availability in this handoff, not
                        // in a later task after the workspace has been exposed.
                        if controller.finishWorkspacePreparation() {
                            WorkspaceCommandState.shared.refreshForWorkspacePresentation()
                            controller.recordWorkspaceReadiness("workspace-presented")
                        }
                    }
            } else {
                // Player preparation has no measurable fraction of total work.
                ProgressView("Preparing Project")
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 360)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
            .frame(minWidth: 800, minHeight: 720)
            .operationProgress(
                importOperation,
                outcome: controller.importOutcome,
				completionPending: controller.isImporting,
				completionRequested: controller.pendingCaptionImport != nil || controller.captionImportMessage != nil,
                returnWindow: projectWindowSaveCoordinator.attachedWindow,
                waitsForReturnWindow: true,
                dismissed: restoreImportFocus
            )

    }

    private func requestProjectPreparation() {
        projectPlayer.selectEditPointTrack(controller.activeTimelineTrackID, in: controller.project)
        projectPlayer.requestPreparation(
            project: controller.project,
            mediaURLs: controller.resolvedMediaURLs(),
            initialTime: controller.timelinePlayhead
        )
    }

    private func finishInitialPreparationIfPossible() {
        guard canFinishInitialPreparation, projectWindowSaveCoordinator.acceptsWorkspaceCommands else { return }
		hasHandledInitialPreparation = true
		StandaloneClipCommandContext.workspacePrepared(controller.document, succeeded: projectPlayer.errorMessage == nil)
		if projectPlayer.errorMessage != nil { projectPlayer.showPreviewFailure() }
    }

    private var canFinishInitialPreparation: Bool {
        !hasHandledInitialPreparation && !controller.isPreparingProject &&
            windowActivity == .key && projectWindowSaveCoordinator.attachedWindow != nil &&
            !projectWindowSaveCoordinator.isResolvingClose
    }

    private func finishPreviewRecovery() {
        controller.finishInitialPreviewFailureReview()
        let recovery = pendingPreviewRecovery
        pendingPreviewRecovery = nil
        switch recovery {
        case .retry:
            projectPlayer.retryPreview(project: controller.project,
                mediaURLs: controller.resolvedMediaURLs(), initialTime: controller.timelinePlayhead)
        case .removeTransition(let id): controller.deleteTransition(id: id)
        case nil: break
        }
    }

    private var importOperation: OperationProgress? {
        guard controller.isImporting, controller.importDetail != nil else { return nil }
		if controller.importingOnlyCaptions && !controller.mediaFiles.isBusy {
			var captions = OperationProgress(title: "Importing Captions", progress: controller.importProgress,
				announceCompletion: false, announcesUpdates: false)
			if controller.canCancelImport { captions.cancel = { controller.cancelImport() } }
			return captions
		}
        var operation = OperationProgress(
            title: "Importing Files",
            progress: controller.mediaFiles.progress ?? controller.importProgress,
            detail: controller.mediaFiles.isBusy ? controller.mediaFiles.detail ?? controller.mediaFiles.operationTitle : controller.importDetail
        )
        if controller.canCancelImport { operation.cancel = { controller.cancelImport() } }
        return operation
    }

	private func restoreImportFocus() {
		let finish: () -> Void = { [weak controller, request = $initialImportFocusRequest] in
			guard let controller, !controller.finishProjectSourceImportFocus() else { return }
			request.wrappedValue += 1
		}
		if let report = controller.pendingCaptionImport {
			controller.pendingCaptionImport = nil
			captionEditorWindows.review(report, finished: finish)
		} else {
			finish()
		}
	}

    private var editor: some View {
        HSplitView {
            MacEditorPane("Project") {
                ProjectBrowserView(
                    controller: controller,
                    openClipEditor: clipEditorWindows.openFromProjectSource,
                    workspacePaneLinks: workspacePaneLinks,
                    initialImportFocusRequest: initialImportFocusRequest
                )
            }
                .frame(minWidth: 210, idealWidth: 260, maxWidth: 360)
                .disabled(controller.recordingSession != nil)

            VSplitView {
                MacEditorPane("Editor") {
                    ProjectViewerView(
                        controller: controller,
                        openClipEditor: clipEditorWindows.open,
                        workspacePaneLinks: workspacePaneLinks,
                        viewModel: projectPlayer
                    )
                }
                .frame(minHeight: 360, idealHeight: workspaceHeight * 0.67)
                .layoutPriority(1)

                MacEditorPane("Timeline") {
                    ProjectTimelineView(
                        controller: controller,
                        openClipEditor: clipEditorWindows.openFromTimeline,
                        openCaptionEditor: captionEditorWindows.open,
                        workspacePaneLinks: workspacePaneLinks
                    )
                }
                .frame(minWidth: 460)
                .frame(minHeight: 240 + 100 * (textSize.scale - 1),
                       idealHeight: max(240 + 100 * (textSize.scale - 1), workspaceHeight * 0.33))
                .disabled(controller.recordingSession != nil)
            }
            if let tool = controller.toolPane {
                MacEditorPane(tool.title) {
                    toolContent(tool)
                }
                .frame(minWidth: 400, idealWidth: 440, maxWidth: 560, maxHeight: .infinity)
                .background(EditorTheme.controlSurface)
            }
        }
        .frame(minWidth: controller.toolPane == nil ? 800 : 1080, minHeight: 720)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { workspaceHeight = $0 }
    }

    @ViewBuilder
    private func toolContent(_ tool: WorkspaceTool) -> some View {
        switch tool {
        case .transitions, .quickFade, .quickCrossDissolve, .quickCrossFade, .transitionEditor:
            if let session = controller.transitionToolSession {
                TransitionToolView(controller: controller, session: session,
                    focusRevision: controller.toolFocusRevision,
                    returnWindow: projectWindowSaveCoordinator.attachedWindow)
                    .id(session.id)
            }
        case .generator:
            if let session = controller.generatorSession {
                GeneratorView(session: session, focusRevision: controller.toolFocusRevision,
                    close: controller.requestCloseToolPane, finished: controller.dismissGenerator)
                    .id(session.id)
            }
        case .caption:
            if let session = captionEditorWindows.activeSession {
                CaptionEditorView(session: session, focusRevision: controller.toolFocusRevision,
                    cancel: controller.requestCloseToolPane)
					.id(session.id)
            }
        case .describer, .voicer:
            if let session = controller.recordingSession {
                ProjectRecordingView(session: session, focusRevision: controller.toolFocusRevision)
                    .id(session.id)
            }

        }
    }


}

struct ProjectViewerView: View {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @AppStorage(AppPreferenceKey.portraitVideo) private var portraitVideo = false
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    fileprivate enum AccessibilityTarget: Hashable {
        case heading
        case videoFrame
        case playhead
        case goToBeginning
        case previousEdit
        case blade
        case nextEdit
        case goToEnd
        case goToVideoEnd
        case markIn
        case clearIn
        case markOut
        case clearOut
        case timecode
        case stepBackward
        case skipBackward
        case playPause
        case skipForward
        case stepForward
    }

    @ObservedObject var controller: ProjectController
    let openClipEditor: (EditorSelection) -> Void
    let workspacePaneLinks: Namespace.ID
    @ObservedObject var viewModel: ProjectPlayerViewModel
    @StateObject private var focusScope = EditorAccessibilityFocusScope()
    @AccessibilityFocusState(for: .voiceOver) private var focusedAccessibilityTarget: AccessibilityTarget?
    @Environment(\.controlActiveState) private var windowActivity
    @State private var pendingProjectPlayheadFocus: WorkspaceFocusRequest?
    @State private var controlsHeight: CGFloat = 240
    @State private var availableWidth: CGFloat = 0
    @FocusState private var paneCommandKeyboardTarget: AccessibilityTarget?

    private var controlsBesideVideo: Bool {
        PortraitEditorLayout.placesControlsBesideVideo(enabled: portraitVideo,
            width: availableWidth - (portraitControlsWidth - PortraitEditorLayout.controlsWidth))
    }

    private var portraitControlsWidth: CGFloat {
        max(PortraitEditorLayout.controlsWidth, 332 * textSize.scale)
    }

    private var viewerLayout: AnyLayout {
        controlsBesideVideo
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))
    }

    init(controller: ProjectController, openClipEditor: @escaping (EditorSelection) -> Void,
         workspacePaneLinks: Namespace.ID, viewModel: ProjectPlayerViewModel) {
        self.controller = controller
        self.openClipEditor = openClipEditor
        self.workspacePaneLinks = workspacePaneLinks
        self.viewModel = viewModel
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Editor")
                .editorFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLinkedGroup(id: "workspace-panes", in: workspacePaneLinks)
                .accessibilityIdentifier("trimato.editor.heading")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, EditorTheme.paneInset)
                .padding(.vertical, 6)
                .background(EditorTheme.raisedSurface)
                .focusable(!viewModel.canControlPlayback || controller.recordingSession != nil)
                .focused($paneCommandKeyboardTarget, equals: .heading)
                .accessibilityFocused($focusedAccessibilityTarget, equals: .heading)

            Divider()

            if let session = controller.recordingSession {
                RecordingEditorPreview(session: session, project: controller.project)
            } else {
                viewerLayout {
                    videoArea
                    controlsArea
                        .frame(width: controlsBesideVideo ? portraitControlsWidth : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
                }
            }
        }
        .frame(minHeight: controlsBesideVideo ? max(320, controlsHeight + 40) : controlsHeight + 200)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .accessibilityIdentifier("trimato.editor.root")
        .background(EditorAccessibilityFocusBridge(scope: focusScope))
        .focusedObject(viewModel)
        .onAppear {
            controller.installProjectPlayer(viewModel)
            viewModel.selectEditPointTrack(controller.activeTimelineTrackID, in: controller.project)
            controller.installEditorAccessibilityFocusProvider { [weak focusScope] in
                focusScope?.containsInputFocus == true
            }
            viewModel.scopeKeyboardCommands { [weak focusScope, weak controller] in
                controller?.acceptsWorkspaceCommands == true &&
                    (NSWorkspace.shared.isVoiceOverEnabled || controller?.timelineHasKeyboardFocus != true) &&
                    focusScope?.containsInputFocus == true
            }
            viewModel.onBladeAtPlayhead { [weak controller] in
                controller?.splitClipAtPlayhead()
            }
            viewModel.onStandardTransition { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.requestTransition(at: viewModel.currentTime)
            }
            viewModel.onQuickCrossTransition { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.requestQuickTransition(at: viewModel.currentTime, mode: .quickCross)
            }
            viewModel.onQuickFade { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.requestQuickTransition(at: viewModel.currentTime, mode: .quickFade)
            }
            viewModel.onOpenClipAtPlayhead { [weak controller, weak viewModel] in
                guard let controller, let viewModel,
                      let selection = controller.editorClipSelection(at: viewModel.currentTime) else { return }
                openClipEditor(selection)
            }
            viewModel.onOpenGenerator { [weak controller] in
                controller?.requestGenerator()
            }
            viewModel.onSelectAdjacentTrack { [weak controller] offset in
                controller?.selectAdjacentTrack(offset, restoreTimelineFocus: false)
            }
            viewModel.onPositionActiveClipHead { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.positionActiveAdditionalTrackClip(edge: .head, at: viewModel.currentTime)
            }
            viewModel.onPositionActiveClipTail { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.positionActiveAdditionalTrackClip(edge: .tail, at: viewModel.currentTime)
            }
            viewModel.onTrimActiveClipStart { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.trimActiveTrackClip(edge: .head, at: viewModel.currentTime)
            }
            viewModel.onTrimActiveClipEnd { [weak controller, weak viewModel] in
                guard let controller, let viewModel else { return }
                controller.trimActiveTrackClip(edge: .tail, at: viewModel.currentTime)
            }
        }
        .onChange(of: controller.activeTimelineTrackID) { _, trackID in
            viewModel.selectEditPointTrack(trackID, in: controller.project)
        }
        .onChange(of: controller.editorFocusRestoreRequest) {
            restoreProjectPlayheadFocus()
        }
        .onChange(of: windowActivity) { _, activity in
            // Application switching must not dismiss native focus. Reconcile
            // command ownership from the observed binding when returning.
            if activity == .key, focusedAccessibilityTarget != nil {
                focusScope.recordVoiceOverFocus(true)
            }
        }
        .onChange(of: controller.workspaceNavigation) { _, request in
            guard request.pane != .editor else { return }
            pendingProjectPlayheadFocus = nil
            paneCommandKeyboardTarget = nil
        }
        .task(id: windowActivity == .key && viewModel.canControlPlayback ? pendingProjectPlayheadFocus : nil) {
            guard windowActivity == .key, let request = pendingProjectPlayheadFocus,
                  viewModel.canControlPlayback else { return }
            await Task.yield()
            guard !Task.isCancelled, controller.workspaceNavigation == request else { return }
            restoreProjectPlayheadFocus()
        }
        .onChange(of: controller.workspaceFocusRequest) { _, request in
            guard request.pane == .editor, controller.workspaceNavigation.pane == .editor, controller.acceptsWorkspaceCommands else { return }
            pendingProjectPlayheadFocus = nil
            let target: AccessibilityTarget = viewModel.canControlPlayback && controller.recordingSession == nil ? .playhead : .heading
            viewModel.refreshAccessibilityValueForFocus()
			let keyboardHere = paneCommandKeyboardTarget == target
			let voiceOverHere = focusedAccessibilityTarget == target
			TimelineFocusDiagnostics.record("editor-command target=\(target) keyboardHere=\(keyboardHere) voiceOverHere=\(voiceOverHere)")
			if EditorAccessibilityFocusScope.needsVoiceOverDestination(
				voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled,
				keyboardAtDestination: keyboardHere, voiceOverAtDestination: voiceOverHere) {
				focusedAccessibilityTarget = target
			} else {
				if voiceOverHere { focusScope.recordVoiceOverFocus(true) }
				paneCommandKeyboardTarget = target
			}
        }
        .onChange(of: focusedAccessibilityTarget) { _, target in
			TimelineFocusDiagnostics.record("editor-voiceover target=\(String(describing: target))")
			focusScope.recordVoiceOverFocus(target != nil)
            if target != nil { controller.setProjectInfoTarget(.editor) }
        }
        .onDisappear { focusScope.recordVoiceOverFocus(false) }
        // Timeline edits rebuild playback in the background. They must never
        // present a sheet or announce preparation over the active Cutting Board.
        .onChange(of: viewModel.isPreparing) { _, preparing in
            preparationChanged(preparing)
        }
    }

    // Explicit Prepare Playback action; initial loading belongs to the workspace.
    private func prepare() {
        viewModel.prepare(project: controller.project,
                          mediaURLs: controller.resolvedMediaURLs(),
                          initialTime: controller.timelinePlayhead)
    }

    private func restoreProjectPlayheadFocus() {
        guard controller.workspaceNavigation.pane == .editor else {
            pendingProjectPlayheadFocus = nil
            return
        }
        guard focusScope.boundaryView?.window?.isKeyWindow == true else {
            pendingProjectPlayheadFocus = controller.workspaceNavigation
            return
        }
        guard viewModel.canControlPlayback else {
            pendingProjectPlayheadFocus = controller.workspaceNavigation
            return
        }
        pendingProjectPlayheadFocus = nil
        viewModel.refreshAccessibilityValueForFocus()
        paneCommandKeyboardTarget = .playhead
    }

    private func preparationChanged(_ isPreparing: Bool) {
        if isPreparing { return }
        let request = pendingProjectPlayheadFocus
        Task { @MainActor in
            await Task.yield()
            if let request, pendingProjectPlayheadFocus == request,
               controller.workspaceNavigation == request,
               viewModel.presentedPreviewFailure == nil,
               viewModel.canControlPlayback {
                restoreProjectPlayheadFocus()
            }
        }
    }

	private var videoArea: some View {
		EditorVideoPreview(
			player: viewModel.player,
			captionCues: controller.project.visibleCaptionCues,
			captionDuration: controller.project.duration,
			captionRenderSize: controller.project.format.width.flatMap { width in
				controller.project.format.height.map { height in
					CGSize(width: width, height: height)
				}
			},
			accessibleFrame: controller.project.hasTimelineVideo,
			frameDescription: viewModel.accessibilityTimecodeLabel,
			focus: $focusedAccessibilityTarget,
			focusTarget: .videoFrame
		) {
			if !controller.project.tracks.contains(where: { !$0.clips.isEmpty }) {
				Text("Add a clip to the project timeline")
					.foregroundStyle(.primary)
					.padding(12)
					.background(EditorTheme.controlSurface, in: RoundedRectangle(cornerRadius: 6))
			} else if viewModel.isPreparing {
				EmptyView()
			} else if viewModel.preparationWasCancelled {
				Button("Retry Project Preview", action: prepare)
					.padding(12)
					.background(EditorTheme.controlSurface, in: RoundedRectangle(cornerRadius: 6))
			} else if viewModel.errorMessage != nil {
				VStack(spacing: 12) {
					Text("Project preview unavailable")
						.editorFont(.headline)
					Button("Show Preview Error") { viewModel.showPreviewFailure() }
				}
				.padding()
				.frame(maxWidth: 480)
				.background(EditorTheme.controlSurface, in: RoundedRectangle(cornerRadius: 6))
			}
		}
	}

    private var controlsArea: some View {
        ProjectPlaybackControls(controller: controller, viewModel: viewModel,
                                focusedAccessibilityTarget: $focusedAccessibilityTarget,
                                paneCommandKeyboardTarget: $paneCommandKeyboardTarget)
            .equatable()
    }
}

// Project edits update marker indicators independently of the native controls
// and their focus bindings. Player and preference changes still update controls.
private struct ProjectPlaybackControls: View, Equatable {
    let controller: ProjectController
    let viewModel: ProjectPlayerViewModel
    var focusedAccessibilityTarget: AccessibilityFocusState<ProjectViewerView.AccessibilityTarget?>.Binding
    var paneCommandKeyboardTarget: FocusState<ProjectViewerView.AccessibilityTarget?>.Binding

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controller === rhs.controller && lhs.viewModel === rhs.viewModel
    }

    var body: some View {
        ProjectPlaybackControlsPresentation(controller: controller, viewModel: viewModel,
                                            focusedAccessibilityTarget: focusedAccessibilityTarget,
                                            paneCommandKeyboardTarget: paneCommandKeyboardTarget)
    }
}

private struct ProjectPlaybackControlsPresentation: View {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    let controller: ProjectController
    @ObservedObject var viewModel: ProjectPlayerViewModel
    @State private var controlsWidth: CGFloat = 460
    @State private var jumpInput: JumpToTimeInput?
    @State private var jumpCompleted = false
    var focusedAccessibilityTarget: AccessibilityFocusState<ProjectViewerView.AccessibilityTarget?>.Binding
    var paneCommandKeyboardTarget: FocusState<ProjectViewerView.AccessibilityTarget?>.Binding

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .top) {
                ProjectLivePlayhead(player: viewModel,
                                    focusedAccessibilityTarget: focusedAccessibilityTarget,
                                    paneCommandKeyboardTarget: paneCommandKeyboardTarget)
                    .equatable()
                ProjectLiveMarkerIndicators(controller: controller, player: viewModel)
                    .frame(height: 12)
                    .offset(y: -9)
            }

            projectTimecode
            moveAndEditGroup
            detailLayout {
                markersGroup
                playbackGroup
                    .frame(width: detailsBesideEachOther ? playbackWidth : nil, alignment: .leading)
            }

        }
        .padding(.horizontal, EditorTheme.paneInset)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlsWidth = $0 }
        .background(EditorTheme.controlSurface)
        .sheet(item: $jumpInput, onDismiss: {
            let target: ProjectViewerView.AccessibilityTarget = jumpCompleted ? .playhead : .timecode
            Task { @MainActor in
                await Task.yield()
                ClipEntryDiagnostics.record("jump.editor.return target=\(target)")
                // Match the established Editor pane handoff: native keyboard focus
                // moves to the control without a second accessibility-focus write.
                paneCommandKeyboardTarget.wrappedValue = target
            }
        }) { input in
            JumpToTimeView(input: input, cancel: { jumpInput = nil }, seek: viewModel.jump) {
                jumpCompleted = true
                jumpInput = nil
            }
        }
    }

    private var markerWidth: CGFloat {
        EditorControlLayout.markerRowWidth(inValue: viewModel.inMarkerDisplay,
            outValue: viewModel.outMarkerDisplay, textSize: textSize)
    }
    private var playbackWidth: CGFloat { EditorControlLayout.playbackWidth(textSize: textSize) }
    private var detailsBesideEachOther: Bool {
        detailContentWidth >= markerWidth + playbackWidth + EditorTheme.sectionSpacing
    }
    private var detailContentWidth: CGFloat { max(0, controlsWidth - 2 * EditorTheme.paneInset) }
    private var detailWidth: CGFloat {
        detailsBesideEachOther ? detailContentWidth - playbackWidth - EditorTheme.sectionSpacing : detailContentWidth
    }
    private var detailLayout: AnyLayout {
        detailsBesideEachOther ? AnyLayout(HStackLayout(alignment: .top, spacing: EditorTheme.sectionSpacing))
            : AnyLayout(VStackLayout(spacing: 6))
    }
    private var markerRowLayout: AnyLayout {
        detailWidth >= markerWidth ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
    }

    private var moveAndEditGroup: some View {
        GroupBox {
            HStack(spacing: 8) {
                Button { viewModel.goToStart() } label: { Image(systemName: "backward.end.fill") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Go to beginning")
                    .accessibilityIdentifier("trimato.editor.go-to-beginning")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .goToBeginning)
                Button { viewModel.goToPreviousEdit() } label: { Image(systemName: "chevron.left.2") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Previous edit point")
                    .accessibilityIdentifier("trimato.editor.previous-edit")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .previousEdit)
                Button { controller.splitClipAtPlayhead() } label: { Image(systemName: "scissors") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Blade at playhead")
                    .accessibilityHint("Splits the primary timeline clip beneath the playhead")
                    .accessibilityIdentifier("trimato.editor.blade")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .blade)
                Button { viewModel.goToNextEdit() } label: { Image(systemName: "chevron.right.2") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Next edit point")
                    .accessibilityIdentifier("trimato.editor.next-edit")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .nextEdit)
                Button { viewModel.goToEnd() } label: { Image(systemName: "forward.end.fill") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Go to end")
                    .accessibilityIdentifier("trimato.editor.go-to-end")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .goToEnd)
                Button { viewModel.goToVideoEnd() } label: { Image(systemName: "film.stack") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Go to end of video")
                    .accessibilityIdentifier("trimato.editor.go-to-video-end")
                    .accessibilityFocused(focusedAccessibilityTarget, equals: .goToVideoEnd)
            }
            .editorFont(.body)
            .foregroundStyle(EditorTheme.accent(for: accentChoice))
            .padding(.top, 2)
        } label: {
            Text("Move and Edit").editorFont(.headline).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!viewModel.canControlPlayback)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Move and Edit")
        .accessibilityIdentifier("trimato.editor.move-and-edit")
    }

    private var markersGroup: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                markerRowLayout {
                    Button { viewModel.markIn() } label: { Text("Mark In").editorFont(.body) }
                        .fixedSize()
                        .accessibilityIdentifier("trimato.editor.mark-in")
                        .accessibilityFocused(focusedAccessibilityTarget, equals: .markIn)
                    Text("In: \(viewModel.inMarkerDisplay)").monospacedDigit()
                    Button { viewModel.clearIn() } label: { Text("Clear In").editorFont(.body) }
                        .fixedSize()
                        .disabled(viewModel.inMarker == nil)
                        .accessibilityIdentifier("trimato.editor.clear-in")
                        .accessibilityFocused(focusedAccessibilityTarget, equals: .clearIn)
                }
                markerRowLayout {
                    Button { viewModel.markOut() } label: { Text("Mark Out").editorFont(.body) }
                        .fixedSize()
                        .accessibilityIdentifier("trimato.editor.mark-out")
                        .accessibilityFocused(focusedAccessibilityTarget, equals: .markOut)
                    Text("Out: \(viewModel.outMarkerDisplay)").monospacedDigit()
                    Button { viewModel.clearOut() } label: { Text("Clear Out").editorFont(.body) }
                        .fixedSize()
                        .disabled(viewModel.outMarker == nil)
                        .accessibilityIdentifier("trimato.editor.clear-out")
                        .accessibilityFocused(focusedAccessibilityTarget, equals: .clearOut)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
        } label: {
            Text("Markers").editorFont(.headline).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!viewModel.canControlPlayback)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Markers")
        .accessibilityIdentifier("trimato.editor.markers")
    }

    private var playbackGroup: some View {
        GroupBox {
            VStack(spacing: 4) {
                transportControls.fixedSize()
                if viewModel.isPlaying, viewModel.playbackRate != 1 {
                    Text(viewModel.playbackRate < 0
                         ? "\(Int(abs(viewModel.playbackRate))) times backward"
                         : "\(Int(viewModel.playbackRate)) times forward")
                        .editorFont(.caption1, design: .monospaced, weight: .medium)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(EditorTheme.raisedSurface, in: Capsule())
                        .accessibilityHidden(true)
                }

            }
            .padding(.top, 2)
        } label: {
            Text("Playback").editorFont(.headline).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!viewModel.canControlPlayback)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback")
        .accessibilityIdentifier("trimato.editor.playback")
    }

    private var projectTimecode: some View {
        Button {
            jumpCompleted = false
            jumpInput = viewModel.prepareJumpToTime()
        } label: {
            VStack(spacing: 2) {
                ProjectLiveTimecode(clock: viewModel.playbackClock, showingFrames: viewModel.showingFrames)
                    .editorFont(.title3, design: .monospaced, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(EditorTheme.accent(for: accentChoice))
                Text(viewModel.showingFrames ? "Frames" : "Timecode")
                    .editorFont(.caption2, design: .monospaced)
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .accessibilityHidden(true)
        }
        .buttonStyle(.borderless)
        .disabled(!viewModel.canControlPlayback)
        .accessibilityLabel("Project timecode")
        .accessibilityHint("Opens Timecode Jumper")
        .accessibilityValue(viewModel.accessibilityTimecodeLabel)
        .focused(paneCommandKeyboardTarget, equals: .timecode)
        .accessibilityIdentifier("trimato.editor.timecode")
        .accessibilityFocused(focusedAccessibilityTarget, equals: .timecode)
    }

    private var transportControls: some View {
        HStack(spacing: 8) {
            Button { viewModel.stepBackward() } label: {
                Image(systemName: "backward.frame.fill").editorFont(.body)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Step backward one frame")
            .accessibilityIdentifier("trimato.editor.step-backward")
            .accessibilityFocused(focusedAccessibilityTarget, equals: .stepBackward)
            Button { viewModel.seekBackward() } label: {
                Image(systemName: "gobackward.10").editorFont(.body)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Skip back 10 seconds")
            .accessibilityIdentifier("trimato.editor.skip-backward")
            .accessibilityFocused(focusedAccessibilityTarget, equals: .skipBackward)
            Button { viewModel.togglePlayback() } label: {
                Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                    .editorFont(.body)
            }
            .buttonStyle(.borderedProminent)
            .tint(EditorTheme.controlAccent(for: accentChoice))
            .accessibilityLabel(viewModel.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("trimato.editor.play-pause")
            .accessibilityFocused(focusedAccessibilityTarget, equals: .playPause)
            Button { viewModel.seekForward() } label: {
                Image(systemName: "goforward.10").editorFont(.body)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Skip forward 10 seconds")
            .accessibilityIdentifier("trimato.editor.skip-forward")
            .accessibilityFocused(focusedAccessibilityTarget, equals: .skipForward)
            Button { viewModel.stepForward() } label: {
                Image(systemName: "forward.frame.fill").editorFont(.body)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Step forward one frame")
            .accessibilityIdentifier("trimato.editor.step-forward")
            .accessibilityFocused(focusedAccessibilityTarget, equals: .stepForward)
        }
        .tint(EditorTheme.accent(for: accentChoice))
    }
}

private struct ProjectLiveMarkerIndicators: View {
    @ObservedObject var controller: ProjectController
    @ObservedObject var player: ProjectPlayerViewModel

    var body: some View {
        ProjectMarkerIndicators(markers: controller.project.markerTrack?.sortedMarkers ?? [],
                                duration: player.duration)
    }
}

/// A native sheet keeps error details and recovery actions in their own navigable context.
struct ProjectPreviewFailureSheet: View {
    let failure: ProjectPreviewFailure
    let retry: () -> Void
    let removeTransition: (UUID) -> Void
    let dismiss: () -> Void
    @AccessibilityFocusState private var messageFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(failure.title).editorFont(.headline)
            Text(failure.message)
                .textSelection(.enabled)
                .accessibilityFocused($messageFocused)
            HStack {
                Button("Retry Preview", action: retry)
                if let id = failure.transitionID {
                    Button("Remove Transition", role: .destructive) { removeTransition(id) }
                }
                Spacer()
                Button("Close", action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { messageFocused = true }
    }
}

// Marker edits must not reapply the focused slider's accessibility value.
// The clock updates the native slider independently of its spoken presentation.
private struct ProjectLivePlayhead: View, Equatable {
    let player: ProjectPlayerViewModel
    var focusedAccessibilityTarget: AccessibilityFocusState<ProjectViewerView.AccessibilityTarget?>.Binding
    var paneCommandKeyboardTarget: FocusState<ProjectViewerView.AccessibilityTarget?>.Binding

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.player === rhs.player }

    var body: some View {
        ProjectPlayheadPresentation(player: player,
                                    focusedAccessibilityTarget: focusedAccessibilityTarget,
                                    paneCommandKeyboardTarget: paneCommandKeyboardTarget)
    }
}

private struct ProjectPlayheadPresentation: View {
    @ObservedObject var player: ProjectPlayerViewModel
    var focusedAccessibilityTarget: AccessibilityFocusState<ProjectViewerView.AccessibilityTarget?>.Binding
    var paneCommandKeyboardTarget: FocusState<ProjectViewerView.AccessibilityTarget?>.Binding

    var body: some View {
        ProjectPlayheadSlider(player: player, clock: player.playbackClock,
                              focusedAccessibilityTarget: focusedAccessibilityTarget,
                              paneCommandKeyboardTarget: paneCommandKeyboardTarget)
            .disabled(!player.canControlPlayback)
            .tint(EditorTheme.playhead)
    }
}

private struct ProjectPlayheadSlider: View {
    @AppStorage(AppPreferenceKey.timecodeFeedback) private var feedback = TimecodeFeedback.whenStopped
    let player: ProjectPlayerViewModel
    @ObservedObject var clock: ProjectPlaybackClock
    var focusedAccessibilityTarget: AccessibilityFocusState<ProjectViewerView.AccessibilityTarget?>.Binding
    var paneCommandKeyboardTarget: FocusState<ProjectViewerView.AccessibilityTarget?>.Binding

    var body: some View {
        NativePlayheadSlider(value: Binding(get: {
            player.duration.isPositive ? clock.time.seconds / player.duration.seconds : 0
        }, set: { player.seek(toFraction: $0) }), step: player.playbackFractionStep,
            label: "Project playhead", identifier: "trimato.editor.playhead",
            spokenValue: { fraction in
                player.isPlaying
                    ? player.spokenTimecode(at: ProjectTime(seconds: fraction * player.duration.seconds))
                    : player.playheadAccessibilityValue
            }, feedback: feedback, isMoving: { player.isPlayheadMoving },
            announcesValueChanges: { player.announcesPlayheadValueChanges },
			playheadUpdateRevision: clock.preparationRevision, onPlayheadUpdated: player.finishPlayheadUpdate,
			onWindowReady: player.connectEditorPlayhead)
            .accessibilityFocused(focusedAccessibilityTarget, equals: .playhead)
            .focused(paneCommandKeyboardTarget, equals: .playhead)
    }
}

struct ProjectMarkerIndicators: View {
    let markers: [TimelineMarker]
    let duration: ProjectTime

    var body: some View {
        // Drawing markers must not insert accessibility-layout descendants
        // into the Editor pane each time the marker key is pressed.
        Canvas { context, size in
            for marker in markers where marker.time >= .zero && marker.time <= duration {
                var symbol = context.resolve(Image(systemName: marker.type == .chapter ? "bookmark.fill" : "diamond.fill"))
                symbol.shading = .color(marker.type == .chapter ? .orange : .accentColor)
                guard symbol.size.height > 0 else { continue }
                let width = 9 * symbol.size.width / symbol.size.height
                let fraction = min(1, max(0, marker.time.seconds / max(duration.seconds, 0.001)))
                let x = 8 + max(0, size.width - 16) * fraction
                context.draw(symbol, in: CGRect(x: x - width / 2, y: 1.5, width: width, height: 9))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ProjectLiveTimecode: View {
    @AppStorage(AppPreferenceKey.timecodeStyle) private var storedStyle = ""
    @AppStorage(AppPreferenceKey.precisionTimecode) private var precisionTimecode = true
    @ObservedObject var clock: ProjectPlaybackClock
    let showingFrames: Bool
    var body: some View {
        Text(AppPreferences.displayTimecode(seconds: clock.time.seconds, frame: clock.frame, milliseconds: precisionTimecode,
            style: showingFrames ? .frames : (TimecodeStyle(rawValue: storedStyle) ?? AppPreferences.timecodeStyle)))
    }
}
