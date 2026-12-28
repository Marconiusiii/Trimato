import AppKit
import OSLog
import Carbon
import UniformTypeIdentifiers
import SwiftUI

nonisolated enum ProjectCommandContext {
    static func resolve<Project>(focused: Project?, active: Project?) -> Project? {
        focused ?? active
    }
}

@main
struct TrimatoApp: App {
    @NSApplicationDelegateAdaptor(TrimatoApplicationDelegate.self) private var appDelegate
    @FocusedObject private var viewModel: VideoPlayerViewModel?
    @FocusedObject private var standalone: StandaloneClipCommandContext?
    @ObservedObject private var clipCommands = ClipEditorCommandRouter.shared
    @FocusedObject private var focusedProjectPlayer: ProjectPlayerViewModel?
    @ObservedObject private var mixer = MixerWindowRegistry.shared
    @ObservedObject private var trackCuttingBoards = TrackCuttingBoardWindowRegistry.shared
    private var projectPlayer: ProjectPlayerViewModel? {
        trackCuttingBoards.activePlayer ?? mixer.activeSession?.player ?? focusedProjectPlayer
    }
    @FocusedObject private var projectController: ProjectController?
    @ObservedObject private var activeProjects = ExternalMediaOpenCoordinator.shared
    @Environment(\.openWindow) private var openWindow
	@Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var supportStore = SupportStore.applicationStore()
	@State private var freezeFrameSession: FreezeFrameWindowSession?

    private var projectCommandController: ProjectController? {
        guard standalone == nil else { return nil }
        return trackCuttingBoards.activeEditor?.session.controller ?? mixer.activeSession?.controller ?? ProjectCommandContext.resolve(
            focused: projectController,
            active: activeProjects.activeProjectController
        )
    }

    var body: some Scene {
        Window("Trimato", id: "project-launcher") {
            ProjectLauncherView()
                .handlesTrimatoMediaOpening()
        }
        .defaultSize(width: 560, height: 680)
        .windowResizability(.contentSize)
        .commands {
            SupportCommands()
            HelpContentsCommands()
            FeedbackCommands()
        }

        Window("Save changes before quitting?", id: "quit-review") {
            QuitReviewWindow().editorAppearance()
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 460, height: 190)

        DocumentGroup(newDocument: { ProjectDocument() }) { file in
            if file.document.project.cuttingBoard != nil {
                StandaloneClipEditorView(document: file.document).editorAppearance().handlesTrimatoMediaOpening()
					.onAppear { ExporterSession.open = openWindow }
            } else {
                EditorWorkspaceView(document: file.document).editorAppearance()
					.onAppear { ExporterSession.open = openWindow }
            }
        }
        .commands { MixerUndoCommands() }
        .commands { WorkspaceCommands() }
        .commands {
            ProjectFileCommands()
            ProjectCloseCommands()
            ContextualExportCommands()
            GetInfoCommands()
            FeedbackCommands()
            SupportCommands()
            HelpContentsCommands()
            CommandGroup(replacing: .appInfo) {
                Button("About Trimato") {
                    openWindow(id: "about")
                }
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Delete Selection (Delete)") {
                    if projectController?.selectedCaptionCue != nil {
                        projectController?.deleteSelectedCaptionCue()
                    } else if projectController?.selectedTimelineClip != nil || projectController?.selectedCutaway != nil || projectController?.selectedTransition != nil {
                        projectController?.deleteSelection()
                    } else {
                        viewModel?.deleteSelection()
                    }
                }
                .disabled(
                    viewModel?.canDeleteSelection != true &&
                    projectController?.selectedTimelineClip == nil &&
                    projectController?.selectedCutaway == nil &&
                    projectController?.selectedTransition == nil
                    && projectController?.selectedCaptionCue == nil
                )
            }
            CommandMenu("Playback") {
                Button("Mixer…") {
                    guard let controller = projectCommandController else { return }
                    MixerWindowRegistry.shared.open(controller: controller)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(projectCommandController?.projectPlayer == nil)
                Divider()
                Button("Play or Pause (Space)") {
                    if let session = mixer.activeSession { session.togglePlayback() }
                    else if let projectPlayer { projectPlayer.togglePlayback() }
                    else { viewModel?.togglePlayPause() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Play Backward (J)") {
                    if let projectPlayer { projectPlayer.pressJ() }
                    else { viewModel?.pressJ() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Play or Pause (K)") {
                    if let session = mixer.activeSession { session.togglePlayback() }
                    else if let projectPlayer { projectPlayer.pressK() }
                    else { viewModel?.pressK() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Play Forward (L)") {
                    if let projectPlayer { projectPlayer.pressL() }
                    else { viewModel?.pressL() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Divider()
                Button("Step Backward (Left Arrow)") {
                    if let projectPlayer { projectPlayer.stepBackward() }
                    else { viewModel?.stepBackward() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasVideo != true)
                Button("Step Forward (Right Arrow)") {
                    if let projectPlayer { projectPlayer.stepForward() }
                    else { viewModel?.stepForward() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasVideo != true)
                Divider()
                Button("Previous Edit Point (Command-Left Arrow)") {
                    if let projectPlayer { projectPlayer.goToPreviousEdit() }
                    else { viewModel?.goToPreviousTimelinePoint() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Next Edit Point (Command-Right Arrow)") {
                    if let projectPlayer { projectPlayer.goToNextEdit() }
                    else { viewModel?.goToNextTimelinePoint() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Go to Beginning (Command-Up Arrow)") {
                    if let projectPlayer { projectPlayer.goToStart() }
                    else { viewModel?.goToStart() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Go to End (Command-Down Arrow)") {
                    if let projectPlayer { projectPlayer.goToEnd() }
                    else { viewModel?.goToEnd() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && viewModel?.hasMedia != true)
                Button("Go to End of Video") {
                    projectPlayer?.goToVideoEnd()
                }
                .disabled(projectPlayer?.canControlPlayback != true)
            }
            CommandMenu("Markers") {
                Button("Add Marker (M)") {
                    guard let projectPlayer else { return }
                    projectPlayer.createMarker?(projectPlayer.precisePlayhead)
                }
                .disabled(projectPlayer?.canControlPlayback != true)
                Button("Add Chapter (Option-M)") {
                    guard let projectPlayer else { return }
                    projectPlayer.createChapter?(projectPlayer.precisePlayhead)
                }
                .disabled(projectPlayer?.canControlPlayback != true)
                Divider()
                Button("Mark In (I)") {
                    if let projectPlayer { projectPlayer.markIn() }
                    else { viewModel?.markIn() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && (viewModel?.hasMedia != true || viewModel?.isExporting == true))
                Button("Mark Out (O)") {
                    if let projectPlayer { projectPlayer.markOut() }
                    else { viewModel?.markOut() }
                }
                .disabled(projectPlayer?.canControlPlayback != true && (viewModel?.hasMedia != true || viewModel?.isExporting == true))
                Divider()
                Button("Clear In") {
                    if let player = clipCommands.activePlayer { player.clearIn() }
                    else if let projectPlayer { projectPlayer.clearIn() }
                    else { viewModel?.clearIn() }
                }
                .keyboardShortcut("i", modifiers: .option)
                .disabled(clipCommands.activePlayer.map { !$0.canClearMarkers || $0.inMarker == nil }
                    ?? (projectPlayer?.inMarker == nil && viewModel?.inMarker == nil))
                Button("Clear Out") {
                    if let player = clipCommands.activePlayer { player.clearOut() }
                    else if let projectPlayer { projectPlayer.clearOut() }
                    else { viewModel?.clearOut() }
                }
                .keyboardShortcut("o", modifiers: .option)
                .disabled(clipCommands.activePlayer.map { !$0.canClearMarkers || $0.outMarker == nil }
                    ?? (projectPlayer?.outMarker == nil && viewModel?.outMarker == nil))
            }
            ClipPlacementCommands()
            CommandMenu("Timeline") {
                Button("Generator…") { projectCommandController?.requestGenerator() }
                    .disabled(projectCommandController == nil)
                Divider()
                Button("Blade at Playhead") { projectCommandController?.splitClipAtPlayhead() }
                    .disabled(projectCommandController?.project.primaryTimeline.isEmpty != false)
				Button("Add Freeze Frame…") {
					guard freezeFrameSession == nil, let controller = projectCommandController,
						  let request = controller.requestFreezeFrame() else { return }
					let session = FreezeFrameWindowSession(controller: controller,
						projectWindow: controller.projectSaveCoordinator?.attachedWindow, request: request)
					freezeFrameSession = session
					let id = session.request.id
					session.open(using: { openWindow(id: FreezeFrameWindowSession.sceneID) },
						dismiss: { dismissWindow(id: FreezeFrameWindowSession.sceneID) }) {
						if freezeFrameSession?.request.id == id { freezeFrameSession = nil }
					}
				}
					.disabled(freezeFrameSession != nil || focusedProjectPlayer == nil || mixer.activeSession != nil ||
						trackCuttingBoards.activePlayer != nil || projectCommandController?.canAddFreezeFrame != true)
                Button("Trim Start to Playhead") {
                    if let projectPlayer { projectPlayer.trimActiveClipStartToPlayhead() }
                    else { viewModel?.trimStartToPlayhead() }
                }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(projectPlayer?.canControlPlayback != true && viewModel?.canTrimStart != true)
                Button("Trim End from Playhead") {
                    if let projectPlayer { projectPlayer.trimActiveClipEndToPlayhead() }
                    else { viewModel?.trimEndFromPlayhead() }
                }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(projectPlayer?.canControlPlayback != true && viewModel?.canTrimEnd != true)
                Button("Add Transition…") { projectCommandController?.requestTransitionForSelection() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(projectCommandController?.project.tracks.contains(where: { !$0.clips.isEmpty }) != true)
                Divider()
                Button("Describer…") { projectCommandController?.requestRecording(.audioDescription) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(projectCommandController == nil)
                Button("Voicer…") { projectCommandController?.requestRecording(.voiceOver) }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(projectCommandController == nil)
                Button("Export Description Transcript…") { projectCommandController?.exportDescriptions() }
                    .disabled(projectCommandController?.project.descriptionTranscriptTrack?.captionCues.isEmpty != false)
				TimelineCaptionMenu(standalone: standalone ?? StandaloneClipCommandContext.active(for: NSApp.keyWindow),
					trackEditor: trackCuttingBoards.activeEditor,
					placementPlayer: clipCommands.activePlayer, viewModel: viewModel,
					projectCommandController: projectCommandController)
                Divider()
                Button("Previous Track") { projectCommandController?.selectAdjacentTrack(-1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(projectCommandController?.project.tracks.isEmpty != false)
                Button("Next Track") { projectCommandController?.selectAdjacentTrack(1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(projectCommandController?.project.tracks.isEmpty != false)
                Divider()
                Menu("Move To…") {
                    ForEach(TimelineMoveDestination.allCases, id: \.self) { destination in
                        Button(destination.title) {
                            guard let controller = projectCommandController,
                                  let target = controller.timelineMoveMenuTarget else { return }
                            controller.moveClip(to: destination, targetID: target)
                        }
                        .disabled(projectCommandController?.timelineMoveMenuTarget.map { id in
                            projectCommandController?.canMoveClip(to: destination, targetID: id) != true
                        } ?? true)
                    }
                }
                Button(projectCommandController?.movingMultipleClips == true ? "Move Clips Earlier" : "Move Clip Earlier") { projectCommandController?.moveSelectedClip(by: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                    .disabled(projectCommandController?.selectedTimelineClip == nil)
                Button(projectCommandController?.movingMultipleClips == true ? "Move Clips Later" : "Move Clip Later") { projectCommandController?.moveSelectedClip(by: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                    .disabled(projectCommandController?.selectedTimelineClip == nil)
                Toggle("Mute Track", isOn: Binding(
                    get: { projectCommandController?.activeTimelineTrack?.isMuted ?? false },
                    set: { projectCommandController?.setActiveTrackMuted($0) }
                ))
                .disabled(projectCommandController?.activeTimelineTrack?.kind != .audio)
            }
        }

		WindowGroup("Creating Project", id: ClipProjectWindow.sceneID, for: UUID.self) { $id in
			if let id, let context = StandaloneClipCommandContext.editor(for: id), context.progressRequested {
				ClipProjectWindow(context: context).editorAppearance()
			} else {
				Color.clear.task { if let id { dismissWindow(id: ClipProjectWindow.sceneID, value: id) } }
			}
		}
		.windowResizability(.contentSize)
		.commandsRemoved()

		Window(FreezeFrameWindowSession.title, id: FreezeFrameWindowSession.sceneID) {
			if let session = freezeFrameSession {
				FreezeFrameDurationWindow(session: session)
					.id(session.request.id)
					.editorAppearance()
			}
		}
		.windowResizability(.contentSize)
		.commandsRemoved()

		WindowGroup("Exporter", id: ExporterSession.sceneID, for: UUID.self) { $id in
			if let id, let session = ExporterSession.windows[id] {
				ExporterWindow(session: session, model: session.model).editorAppearance()
			} else {
				Color.clear.task {
					if let id { dismissWindow(id: ExporterSession.sceneID, value: id) }
					else { dismissWindow(id: ExporterSession.sceneID) }
				}
			}
		}
		.defaultSize(width: 660, height: 660)
		.windowResizability(.contentMinSize)
		.commands { HelpContentsCommands() }

		WindowGroup(ImageSequenceImportDraft.title, id: ImageSequenceImportDraft.sceneID, for: UUID.self) { $id in
			if let id, let draft = ImageSequenceImportDraft.windows[id] {
				ImageSequenceImportOptionsView(draft: draft).editorAppearance()
			} else {
				Color.clear.frame(width: 1, height: 1).task {
					if let id { dismissWindow(id: ImageSequenceImportDraft.sceneID, value: id) }
					else { dismissWindow(id: ImageSequenceImportDraft.sceneID) }
				}
			}
		}
		.windowResizability(.contentSize)
		.commandsRemoved()

        WindowGroup("Trim Silences", id: "trim-silences", for: UUID.self) { $id in
            if let id, let session = TrimSilencesWindows.shared.sessions[id] {
                TrimSilencesWindowView(session: session)
            } else {
                UnavailableTrimSilencesWindow()
            }
        }
        .defaultSize(width: 820, height: 600)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Support Trimato", id: "support-trimato") {
            SupportTrimatoView(store: supportStore)
        }
        .windowResizability(.contentSize)

        Window("About Trimato", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        WindowGroup("Get Info", id: "get-info", for: ProjectInfoSnapshot.self) { $snapshot in
            if let snapshot {
                ProjectInfoView(snapshot: snapshot).editorAppearance()
            }
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Settings {
            TrimatoSettingsView().editorAppearance()
        }

        Window("Third-Party Licenses", id: "ffmpeg-license") {
            FFmpegLicenseView().editorAppearance()
        }
        .defaultSize(width: 720, height: 600)
        .commandsRemoved()
    }
}

private struct GetInfoCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedObject private var projectController: ProjectController?
    @FocusedObject private var viewModel: VideoPlayerViewModel?
    @ObservedObject private var clipCommands = ClipEditorCommandRouter.shared
    @ObservedObject private var activeProjects = ExternalMediaOpenCoordinator.shared

    private var snapshot: ProjectInfoSnapshot? {
        if let context = clipCommands.activeContext {
            return context.controller.projectInfoSnapshot(selection: context.editSelection)
        }
        if let projectController {
            return projectController.projectInfoSnapshot()
        }
        if let viewModel {
            let filename = viewModel.sourceFilename ?? "Clip"
            return ProjectInfoSnapshot(title: "\(filename) Info", rows: [
                ProjectInfoRow("Current Time", time: ProjectTime(seconds: viewModel.currentTime)),
                ProjectInfoRow("Length", time: ProjectTime(seconds: viewModel.duration))
            ])
        }
        return activeProjects.activeProjectController?.projectInfoSnapshot()
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Get Info") {
                if let context = clipCommands.activeContext {
                    Task { @MainActor in
                        let snapshot = await context.controller.projectInfoSnapshotWithTechnicalDetails(
                            selection: context.editSelection
                        )
                        openWindow(id: "get-info", value: snapshot)
                    }
                } else if let projectController {
                    Task { @MainActor in
                        let snapshot = await projectController.projectInfoSnapshotWithTechnicalDetails()
                        openWindow(id: "get-info", value: snapshot)
                    }
                } else if let snapshot {
                    openWindow(id: "get-info", value: snapshot)
                }
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(snapshot == nil)
        }
    }
}

private struct ClipPlacementCommands: Commands {
    @ObservedObject private var clipCommands = ClipEditorCommandRouter.shared

    var body: some Commands {
        CommandMenu("Clip") {
            ForEach(ClipEditorPlacementCommand.allCases) { command in
                if command == .append || command == .insertOnTopWithAudio { Divider() }
                Button(command.title) { clipCommands.perform(command) }
                    .keyboardShortcut(command.key, modifiers: command.modifiers)
                    .disabled(!clipCommands.isAvailable(command))
            }
        }
    }
}

private final class TrimatoApplicationDelegate: NSObject, NSApplicationDelegate {
    private let documents = SingleProjectCoordinator.shared
    private let appearanceController = ApplicationAppearanceController()
    private var projectCommandMonitor: Any?
    private var quitPending = false

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "trimato" {
            documents.openDocument(at: url)
        }
        ExternalMediaOpenCoordinator.shared.receive(urls)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let project = ExternalMediaOpenCoordinator.shared.activeProjectController
        let clips = StandaloneClipCommandContext.editedDocuments
        guard project != nil || !clips.isEmpty else { return .terminateNow }
        guard !quitPending else { return .terminateLater }
        quitPending = true
        Task { @MainActor [weak self] in
            let finish: (Bool) -> Void = { closed in
                self?.quitPending = false
                sender.reply(toApplicationShouldTerminate: closed)
            }
            StandaloneClipCommandContext.reviewForQuit(clips[...]) { allowed in
                guard allowed, let project else { finish(allowed); return }
                MixerWindowRegistry.shared.activeSession?.controller.mixerAdjustmentEditing(false)
                project.closeProjectForQuit(completion: finish)
            }
        }
        return .terminateLater
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Each editor has its own window; do not add automatic tab and merge commands.
        NSWindow.allowsAutomaticWindowTabbing = false
        appearanceController.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = UndoAnnouncements.shared
        documents.refreshRecentProjects()
        projectCommandMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // AppKit invokes local event monitors synchronously on the main thread.
            // Keep the non-Sendable event inside this callback.
            let handled = MainActor.assumeIsolated {
                WorkspaceCommandState.shared.recordShortcut(event)
                if StandaloneClipCommandContext.active(for: event.window?.sheetParent) != nil { return false }
                if let clip = StandaloneClipCommandContext.active(for: event.window),
                   let saveAs = ProjectSaveKeyboard.saveAsCommand(event) {
                    clip.save(as: saveAs)
                    return true
                }
                return ProjectSaveKeyboard.handle(event, controller: ExternalMediaOpenCoordinator.shared.activeProjectController) == nil
            }
            return handled ? nil : event
        }
    }

}

private struct ProjectFileCommands: Commands {
    @ObservedObject private var projectOpening = SingleProjectCoordinator.shared
    @ObservedObject private var mixer = MixerWindowRegistry.shared
    @Environment(\.openWindow) private var openWindow
    @FocusedObject private var standalone: StandaloneClipCommandContext?
    @FocusedObject private var projectController: ProjectController?
    @ObservedObject private var clipCommands = ClipEditorCommandRouter.shared
    private var clipPlacement: ClipPlacementCommandContext? { clipCommands.activeContext }
    @ObservedObject private var activeProjects = ExternalMediaOpenCoordinator.shared

    private var controller: ProjectController? {
        guard standalone == nil else { return nil }
        return mixer.activeSession?.controller ?? projectController ?? clipPlacement?.controller ?? activeProjects.activeProjectController
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Project") {
                ProjectLauncherNavigation.shared.showProjectCreation {
                    openWindow(id: "project-launcher")
                }
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Open Project…") { SingleProjectCoordinator.shared.chooseProject() }
                .keyboardShortcut("o", modifiers: .command)
            Menu("Open Recent") {
                ForEach(projectOpening.recentURLs, id: \.self) { url in
                    Button(url.deletingPathExtension().lastPathComponent) {
                        SingleProjectCoordinator.shared.openDocument(at: url)
                    }
                }
            }

        }
        CommandGroup(after: .newItem) {
            Button("Relink Media Folder...") { controller?.relinkMediaFolder() }
                .disabled(controller?.canRelinkMediaFolder != true)
            Button("Consolidate Clips…") { controller?.mediaFiles.showConsolidation() }
                .disabled(controller == nil || controller?.isImporting == true || controller?.isExporting == true || controller?.isRelinkingMedia == true || controller?.mediaFiles.isBusy == true)
            Button("Import Files\u{2026}") { controller?.importFiles() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(controller == nil || controller?.isImporting == true || controller?.mediaFiles.isBusy == true || controller?.isRelinkingMedia == true)
			Button("Import Image Sequence…") { controller?.chooseImageSequence() }
				.disabled(controller?.canImportImageSequence != true)
        }
    }
}

private struct ProjectCloseCommands: Commands {
    @FocusedValue(\.closeToolPane) private var closeToolPane
    @FocusedObject private var standalone: StandaloneClipCommandContext?
    @FocusedObject private var projectController: ProjectController?
    @ObservedObject private var activeProjects = ExternalMediaOpenCoordinator.shared

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            Button(closeToolPane?.title ?? "Close Tool Pane") { closeToolPane?.action() }
                .disabled(closeToolPane == nil)
            Button("Close Project") {
                (projectController ?? activeProjects.activeProjectController)?.closeProject()
            }
            .disabled(standalone != nil || (projectController == nil && activeProjects.activeProjectController == nil))
        }
    }
}

nonisolated enum ExportCommandDestination: Equatable {
    case project
    case standaloneClip
    case unavailable

    static func resolve(
        hasFocusedProject: Bool,
        hasProjectClipContext: Bool,
        hasStandaloneClip: Bool,
        hasActiveProject: Bool
    ) -> Self {
        if hasFocusedProject || hasProjectClipContext { return .project }
        if hasStandaloneClip { return .standaloneClip }
        if hasActiveProject { return .project }
        return .unavailable
    }
}

private struct ContextualExportCommands: Commands {
    @FocusedObject private var projectController: ProjectController?
    @ObservedObject private var clipCommands = ClipEditorCommandRouter.shared
    private var clipPlacement: ClipPlacementCommandContext? { clipCommands.activeContext }
    @FocusedObject private var viewModel: VideoPlayerViewModel?
    @FocusedObject private var projectCreation: StandaloneClipCommandContext?
    @ObservedObject private var activeProjects = ExternalMediaOpenCoordinator.shared

    private var destination: ExportCommandDestination {
        ExportCommandDestination.resolve(
            hasFocusedProject: projectController != nil,
            hasProjectClipContext: clipPlacement != nil,
            hasStandaloneClip: viewModel != nil,
            hasActiveProject: activeProjects.activeProjectController != nil
        )
    }

    private var project: ProjectController? {
        projectController ?? clipPlacement?.controller ?? activeProjects.activeProjectController
    }

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            if destination == .standaloneClip {
                Button("Create Project from Clip") { projectCreation?.createProject() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(projectCreation?.canCreateProject != true)
            }
            if destination == .project {
                Button("Project Settings\u{2026}") { project?.showProjectSettings() }
                    .disabled(project == nil)
            }
        }
        CommandGroup(replacing: .importExport) {
            switch destination {
            case .project:
                Button("Export Project\u{2026}") { project?.exportProject() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(project?.canExportProject != true)
                Button("Export Web Video…") { project?.exportPicture(web: true) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(project?.canExportProject != true || project?.project.hasTimelineVideo != true)
                Button("Export Frame…") { project?.exportPicture(web: false) }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(project?.canExportFrame != true)
                if project?.isExporting == true {
                    Button("Cancel Project Export") { project?.cancelExport() }
                }
            case .standaloneClip:
                Button("Export Clip\u{2026}") { viewModel?.exportTrimmedClip() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(viewModel?.canExport != true)
                if viewModel?.isExporting == true {
                    Button("Cancel Clip Export") { viewModel?.cancelExport() }
                }
            case .unavailable:
                Button("Export\u{2026}") {}
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(true)
            }
        }
    }
}

nonisolated enum TrimatoFeedback {
    static let recipient = "marco@marconius.com"
    static let subject = "Trimato Feedback"

    static var emailURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [URLQueryItem(name: "subject", value: subject)]
        return components.url
    }
}

private struct HelpContentsCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Trimato Help", action: openContents)
                .keyboardShortcut("?", modifiers: .command)
            Button("Trimato QuickStart", action: openQuickStart)
			Divider()
			Button("Save Export Report…", action: ExportReportSave.save)
        }
    }

    private func openContents() {
        if let message = TrimatoHelp.openContents() {
            showError(message)
        }
    }

    private func openQuickStart() {
        let application = Bundle.main
        guard let bookName = application.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String,
              !bookName.isEmpty else {
            showError("Trimato Help could not be found. Reinstall Trimato.")
            return
        }
        let registration = AHRegisterHelpBookWithURL(application.bundleURL as CFURL)
        guard registration == noErr else {
            showError("Trimato Help could not be registered (error \(registration)). Close Help and try again.")
            return
        }
        let result = AHLookupAnchor(bookName as CFString, "trimato-quickstart-guide" as CFString)
        if result != noErr {
            showError("Trimato QuickStart could not be opened (error \(result)). Close Help and try again.")
        }
    }

    private func showError(_ message: String) {
        ApplicationMessageWindowCoordinator.shared.present(
            ApplicationMessageDescriptor(title: "Help Could Not Be Opened", message: message),
            dismissed: {}
        )
    }
}

private struct FeedbackCommands: Commands {
    @Environment(\.openURL) private var openURL

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Send Trimato Feedback\u{2026}") {
                guard let url = TrimatoFeedback.emailURL else { return }
                openURL(url)
            }
        }
    }
}

private struct SupportCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Support Trimato…") { openWindow(id: "support-trimato") }
        }
    }
}

@MainActor
enum ExportReportSave {
	private static let log = Logger(subsystem: "com.marconius.trimato", category: "ExportReportSave")

	static func save() {
		log.notice("Latest report requested")
		ExportReport.capture { result in
			Task { @MainActor in await present(result) }
		}
	}

	static func save(_ failure: Data) {
		log.notice("Failed export report requested")
		Task { await present(.success(failure)) }
	}

	private static func present(_ result: Result<Data?, Error>) async {
		switch result {
		case .failure:
			log.error("Report read failed")
			showError("Trimato couldn’t read the export report. Export the project again to create a new report.")
		case .success(nil):
			log.notice("No report available")
			showError("Export a project before saving an export report.")
		case .success(let data?):
			log.notice("Report retrieved")
			do {
				try await write(data) {
					let panel = NSSavePanel()
					panel.title = "Save Export Report"
					panel.nameFieldStringValue = "Trimato Export Report.txt"
					panel.allowedContentTypes = [.plainText]
					log.notice("Requesting standalone Save window")
					let response = await panel.begin()
					if response == .cancel { return nil }
					guard response == .OK, let url = panel.url else {
						throw SaveError.invalidResponse
					}
					return url
				}
			} catch SaveError.invalidResponse {
				log.error("Save window returned an unexpected response")
				showError("Choose Save Export Report again and select a destination.")
			} catch {
				log.error("Report write failed")
				showError("Choose a different folder with available space and save the report again.")
			}
		}
	}

	private enum SaveError: Error { case invalidResponse }

	static func write(_ data: Data, chooseDestination: () async throws -> URL?) async throws {
		guard let url = try await chooseDestination() else {
			log.notice("Report save canceled")
			return
		}
		let access = url.startAccessingSecurityScopedResource()
		defer { if access { url.stopAccessingSecurityScopedResource() } }
		try await Task.detached(priority: .utility) {
			try data.write(to: url, options: .atomic)
		}.value
		log.notice("Report saved")
	}

	private static func showError(_ message: String) {
		ApplicationMessageWindowCoordinator.shared.present(
			ApplicationMessageDescriptor(title: "Export Report Could Not Be Saved", message: message),
			dismissed: {}
		)
	}
}

struct TimelineCaptionMenu: View {
	let standalone: StandaloneClipCommandContext?
	let trackEditor: TrackCuttingBoardWindowController?
	let placementPlayer: VideoPlayerViewModel?
	let viewModel: VideoPlayerViewModel?
	let projectCommandController: ProjectController?

	var body: some View {
		Menu("Captions") {
			if let player = standalone?.viewModel {
				ClipCaptionControls(captions: player.captions, ready: player.canClearMarkers,
					canAppend: false, export: player.exportBoardCaptions)
			} else if let board = trackEditor, board.acceptsKeyboardCommands {
				ClipCaptionControls(captions: board.session.captions, ready: board.player.canControlPlayback,
					canAppend: false) {
					let range = board.player.exportRange
					board.session.captions.export(name: board.session.track.name, range: range,
						valid: board.player.hasValidExportSelection, owner: board.session.controller) { [weak board] in
						board?.player.hasValidExportSelection == true && board?.player.exportRange == range
					}
				}
			} else if let player = placementPlayer ?? viewModel {
				ClipCaptionControls(captions: player.captions, ready: player.canClearMarkers,
					canAppend: placementPlayer != nil, export: player.exportBoardCaptions)
			} else {
				Button("New Caption…") { projectCommandController?.requestCaptionEditor() }
					.keyboardShortcut("c", modifiers: [.command, .shift])
					.disabled(projectCommandController?.canRequestCaption != true)
				Button("Finalize Captions") { projectCommandController?.finalizeCaptions() }
					.disabled(projectCommandController?.canFinalizeCaptions != true)
				Button("Export Captions…") { projectCommandController?.exportCaptions() }
					.disabled(projectCommandController?.project.captionTrack?.captionCues.isEmpty != false)
			}
		}
	}
}
