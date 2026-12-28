import Combine
import AVFoundation
import AppKit
import Accessibility
import SwiftUI

nonisolated struct ClipReadyAnnouncementPolicy {
    private var announced = false

    mutating func announcement(ready: Bool, outcome: OperationProgressOutcome) -> AttributedString? {
        guard let message = message(ready: ready, outcome: outcome) else { return nil }
        return ClipLoadingSpeech.announcement(message, completed: true)
    }

    mutating func message(ready: Bool, outcome: OperationProgressOutcome) -> String? {
        guard ready, outcome == .completed, !announced else { return nil }
        announced = true
        return "Clip Ready"
    }
}

@MainActor
final class ClipLoadingPresentation: ObservableObject {
    @Published private(set) var isPresented = false
    private(set) var delayTask: Task<Void, Never>?

    func begin() {
        finish()
        delayTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.isPresented = true
        }
    }

    func finish() {
        delayTask?.cancel()
        delayTask = nil
        // Keep entry blocked until the preparation sheet has dismissed.
    }

    func dismissed() {
        isPresented = false
    }
}

@MainActor
final class SecurityScopedResourceAccess {
    private let startAccess: () -> Bool
    private let stopAccess: () -> Void
    private(set) var isAccessing = false

    init(
        url: URL,
        startAccess: (() -> Bool)? = nil,
        stopAccess: (() -> Void)? = nil
    ) {
        self.startAccess = startAccess ?? { url.startAccessingSecurityScopedResource() }
        self.stopAccess = stopAccess ?? { url.stopAccessingSecurityScopedResource() }
    }

    func begin() {
        guard !isAccessing else { return }
        isAccessing = startAccess()
    }

    func end() {
        guard isAccessing else { return }
        stopAccess()
        isAccessing = false
    }
}

@MainActor
final class StandaloneClipCommandContext: ObservableObject {
	enum Creation {
		case idle, building, ready(TrimatoProject), cancelled, failed(String)

		var requestsDismissal: Bool {
			switch self {
			case .idle, .building: false
			case .ready, .cancelled, .failed: true
			}
		}

	}

	let windowID = UUID()
	@Published var progressRequested = false
	var cancelCreation: (() -> Void)?
	private weak var destination: ProjectDocument?
	private var originalBoard: CuttingBoardFile?
	private var captionRevision: UUID?

	static func editor(for id: UUID) -> StandaloneClipCommandContext? {
		openContexts.allObjects.first { $0.windowID == id }
	}

	func beginTransfer(from board: CuttingBoardFile?) {
		originalBoard = board
		captionRevision = viewModel?.captions.revision
		destination = nil
	}

	func transfer(to project: ProjectDocument) {
		destination = project
	}

	static func workspacePrepared(_ project: ProjectDocument, succeeded: Bool) {
		guard let source = openContexts.allObjects.first(where: { $0.destination === project }) else { return }
		source.destination = nil
		guard succeeded, let board = source.originalBoard, let model = source.viewModel,
			!source.isCreatingProject, !model.isApplyingEdit, !model.isExporting,
			!model.captions.reading, model.captions.revision == source.captionRevision else { return }
		source.captureEdits?()
		source.saveCoordinator?.closeTransferredBoard(matching: board)
	}

	@Published private(set) var creation = Creation.idle
	var isCreatingProject: Bool {
		if case .idle = creation { return false }
		return true
	}
    @Published var creationError: String?
    private(set) weak var viewModel: VideoPlayerViewModel?
    private var createAction: (() -> Void)?
    private static let openContexts = NSHashTable<StandaloneClipCommandContext>.weakObjects()
    weak var saveCoordinator: ProjectWindowSaveCoordinator?
    var captureEdits: (() -> Void)?

    static func active(for window: NSWindow?) -> StandaloneClipCommandContext? {
        guard let window else { return nil }
        return openContexts.allObjects.first { $0.saveCoordinator?.attachedWindow === window }
    }

    static var editedDocuments: [StandaloneClipCommandContext] {
        openContexts.allObjects.filter { context in
            context.captureEdits?()
            return context.saveCoordinator?.attachedWindow?.isVisible == true && context.saveCoordinator?.hasUnsavedChanges == true
        }
    }
    static func reviewForQuit(_ contexts: ArraySlice<StandaloneClipCommandContext>, completion: @escaping (Bool) -> Void) {
        guard let first = contexts.first, let saves = first.saveCoordinator else { completion(true); return }
        saves.requestClose { closed in
            if closed { reviewForQuit(contexts.dropFirst(), completion: completion) }
            else { completion(false) }
        }
    }
    private var viewModelSubscription: AnyCancellable?

    init(viewModel: VideoPlayerViewModel) {
        self.viewModel = viewModel
        Self.openContexts.add(self)
        viewModelSubscription = viewModel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var canCreateProject: Bool {
        !isCreatingProject && viewModel?.canCreateProjectFromClip == true
    }

    func configureCreateAction(_ action: @escaping () -> Void) {
        createAction = action
    }

    func save(as saveAs: Bool = false) {
        guard saveCoordinator?.attachedWindow?.attachedSheet == nil else { return }
        captureEdits?()
        if saveAs { saveCoordinator?.saveAs { _ in } }
        else { saveCoordinator?.save { _ in } }
    }

    func createProject() {
		guard canCreateProject, let createAction else { return }
		creation = .building
		createAction()
    }

    func close() {
        guard NSApp.modalWindow == nil, saveCoordinator?.attachedWindow?.attachedSheet == nil else { return }
        captureEdits?()
        saveCoordinator?.requestClose { _ in }
    }

	func finishCreatingProject(_ result: Creation) {
		guard case .building = creation, result.requestsDismissal else { return }
		creation = result
	}

	func takeCreatedProject() -> TrimatoProject? {
		guard creation.requestsDismissal else { return nil }
		defer { creation = .idle }
		switch creation {
		case .ready(let project): return project
		case .failed(let message): creationError = message
		default: break
		}
		return nil
	}
}

struct ClipProjectProgress: ViewModifier {
	@Environment(\.openWindow) private var openWindow
	@ObservedObject var context: StandaloneClipCommandContext
	let cancel: () -> Void
	let present: (TrimatoProject) -> Void

	func body(content: Content) -> some View {
		content
			.onChange(of: context.isCreatingProject && !context.creation.requestsDismissal) { _, building in
				guard building else { return }
				context.cancelCreation = cancel
				context.progressRequested = true
				openWindow(id: ClipProjectWindow.sceneID, value: context.windowID)
			}
			.onChange(of: context.creation.requestsDismissal && !context.progressRequested, initial: true) { _, finished in
				guard finished else { return }
				if let project = context.takeCreatedProject() { present(project) }
			}
	}
}

struct ClipProjectWindow: View {
	static let sceneID = "creating-clip-project"
	@Environment(\.dismiss) private var dismiss
	@ObservedObject var context: StandaloneClipCommandContext

	var body: some View {
		VStack(alignment: .leading, spacing: 16) {
			ProgressView("Creating Project").progressViewStyle(.linear)
			Button("Cancel") { context.cancelCreation?() }
				.keyboardShortcut(.cancelAction)
				.disabled(context.creation.requestsDismissal)
		}
		.padding(24)
		.frame(minWidth: 360)
		.onChange(of: context.creation.requestsDismissal, initial: true) { _, finished in
			if finished { dismiss() }
		}
		.onDisappear {
			if !context.creation.requestsDismissal { context.cancelCreation?() }
			context.cancelCreation = nil
			context.progressRequested = false
		}
	}
}

@MainActor
final class StandaloneClipEffects {
    let context: ClipPlacementCommandContext
    let preview: ClipPreviewCoordinator
    private let model: VideoPlayerViewModel
    private let source: URL

    init(asset: MediaAssetRecord, model: VideoPlayerViewModel) {
        self.model = model
        source = URL(fileURLWithPath: asset.originalPath)
        if model.standaloneMix != nil {
            preview = ClipPreviewCoordinator(render: { request, progress in
                let rendered = try await ClipFilterRenderer.render(source: request.source, filters: request.filters,
                    audio: request.audio, duration: request.segments.reduce(0) { $0 + $1.duration.seconds },
                    segments: request.segments, audioSettings: request.audioSettings, progress: { progress($0 * 0.8) })
                do {
                    let stereo = try await StandaloneClipMix.stereoAsset(AVURLAsset(url: rendered)) {
                        progress(0.8 + $0 * 0.2)
                    }
                    if let file = stereo.file {
                        try? FileManager.default.removeItem(at: rendered)
                        return file
                    }
                    return rendered
                } catch {
                    try? FileManager.default.removeItem(at: rendered)
                    throw error
                }
            })
        } else {
            preview = ClipPreviewCoordinator()
        }
        var project = TrimatoProject()
        project.media = [asset]
        context = ClipPlacementCommandContext(controller: ProjectController(document: ProjectDocument(project: project)),
            editSelection: .asset(asset.id), segments: model.audioPreviewSegments)
    }

    @discardableResult
    func refresh(force: Bool = false) -> Bool {
        let segments = model.audioPreviewSegments
        guard model.hasMedia, !segments.isEmpty else { return false }
        if context.segments != segments { context.setSegments(segments) }
        let request = ClipPreviewCoordinator.Request(source: source, filters: context.filters,
            audio: context.audioSettings != nil, segments: segments, audioSettings: context.audioSettings)
        if !force, preview.isReady(for: request) { return true }
        preview.update(request, force: force, readiness: { [weak model] ready in
            if !ready { model?.player.pause() }
            model?.completePreviewPreparation(ready: ready)
        }, restoreOriginal: { [model] in model.restoreUnprocessedAudioPreview() },
           commit: { [weak model] asset, url, audio in model?.installFilteredPreview(asset: asset, url: url, audio: audio) })
        return preview.isReady(for: request)
    }
}

private struct StandaloneEffectControls: View {
    let effects: StandaloneClipEffects
    @ObservedObject var model: VideoPlayerViewModel
    @ObservedObject var context: ClipPlacementCommandContext
    @ObservedObject var preview: ClipPreviewCoordinator
    let edited: () -> Void

    init(effects: StandaloneClipEffects, model: VideoPlayerViewModel, edited: @escaping () -> Void) {
        self.edited = edited
        self.effects = effects
        self.model = model
        self.context = effects.context
        self.preview = effects.preview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ClipFiltersView(context: context, beforePlayback: {
                model.player.pause()
                if let window = NSApp.keyWindow { context.hostWindow = window.sheetParent ?? window }
            }, focusChanged: { model.effectControlFocused = $0 })
            switch preview.state {
            case .preparing:
                ProgressView("Applying Clip Effects", value: preview.progress)
                Button("Cancel Preparation") { preview.cancel() }
            case .failed(let message):
                Text(message)
                Button("Retry Preview") { effects.refresh(force: true) }
            case .cancelled:
                Button("Prepare Preview") { effects.refresh(force: true) }
            case .ready: EmptyView()
            }
        }
        .onChange(of: context.filters) { edited(); effects.refresh() }
        .onChange(of: model.audioPreviewSegments, initial: true) { effects.refresh() }
        .onChange(of: preview.state) {
            if preview.state == .cancelled || preview.errorMessage != nil { model.waitingForClipPreview = false }
        }
    }
}

struct StandaloneBoardContent: View {
	@ObservedObject var viewModel: VideoPlayerViewModel
	@ObservedObject var commandContext: StandaloneClipCommandContext
	let editorName: String
	let preparing: Bool
	let needsRelink: Bool
	let effects: StandaloneClipEffects?
	let effectsError: String?
	let announceClipReady: () -> Void
	let relink: () -> Void
	let captureEdits: () -> Void
	let prepareEffects: () async -> Void
	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard

	var body: some View {
		VStack(spacing: 0) {
			ContentView(
				viewModel: viewModel,
				editorHeading: editorName,
				isPreparingSource: preparing,
				entryCompleted: announceClipReady
			)

			footer.fixedSize(horizontal: false, vertical: true)
		}
		.focusedSceneObject(viewModel)
		.focusedSceneObject(commandContext)
		.frame(minWidth: ContentView.standaloneWidth(viewModel, textSize: textSize), idealHeight: 600)
	}

	private var footer: some View {
		VStack(spacing: 0) {
			Divider()
			if needsRelink {
				Text("Locate the original media to continue editing this clip.")
				Button("Relink Media…", action: relink)
			}
			if let effects {
				StandaloneEffectControls(effects: effects, model: viewModel, edited: captureEdits)
					.padding(.horizontal, 20)
					.disabled(viewModel.isExporting || viewModel.isPresentingExportPanel || commandContext.isCreatingProject)
			} else if let effectsError {
				Text(effectsError)
				Button("Retry Clip Effects") { Task { await prepareEffects() } }
			}

			if let mix = viewModel.standaloneMix {
				DisclosureGroup("Mixer") {
					StandaloneClipMixerControls(mix: mix) { value in
						viewModel.setStandaloneMix(value, undoManager: commandContext.saveCoordinator?.attachedWindow?.undoManager)
					}
					.padding(.top, 8)
				}
				.padding(.horizontal, 20)
				.disabled(viewModel.isExporting || viewModel.isPresentingExportPanel || commandContext.isCreatingProject)
			}

			ClipExportControlsView(viewModel: viewModel)
				.padding(.horizontal, 20)
				.padding(.top, 12)

			HStack {
				Spacer()
				Button("Create Project from Clip") {
					commandContext.createProject()
				}
				.buttonStyle(.bordered)
				.disabled(!commandContext.canCreateProject)
				ContextualHelpButton(topic: .clipEditor)
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 12)
			.background(EditorTheme.controlSurface)
		}
	}

}

struct StandaloneClipEditorView: View {
    let document: ProjectDocument
    @StateObject private var saves: ProjectWindowSaveCoordinator
    @State private var needsRelink = false
    @Environment(\.newDocument) private var newDocument
    @Environment(\.controlActiveState) private var windowActivity
    @StateObject private var viewModel: VideoPlayerViewModel
    @StateObject private var commandContext: StandaloneClipCommandContext
    @State private var loadedRequestID: UUID?
    @State private var resourceAccess: SecurityScopedResourceAccess?
    @State private var effects: StandaloneClipEffects?
    @State private var effectsError: String?
    @State private var creationTask: Task<Void, Never>?
    @State private var readyAnnouncement = ClipReadyAnnouncementPolicy()
    @StateObject private var loadingPresentation = ClipLoadingPresentation()

    init(request: ExternalMediaOpenRequest) {
        self.init(document: ProjectDocument(clip: request))
    }

    init(document: ProjectDocument) {
        self.document = document
        _saves = StateObject(wrappedValue: ProjectWindowSaveCoordinator(projectDocument: document))
        let viewModel = VideoPlayerViewModel()
        _viewModel = StateObject(wrappedValue: viewModel)
        _commandContext = StateObject(wrappedValue: StandaloneClipCommandContext(viewModel: viewModel))
    }

    var body: some View {
		StandaloneBoardContent(viewModel: viewModel, commandContext: commandContext,
			editorName: editorName, preparing: loadingPresentation.isPresented, needsRelink: needsRelink,
			effects: effects, effectsError: effectsError, announceClipReady: announceClipReady,
			relink: relink, captureEdits: captureEdits, prepareEffects: prepareEffects)
		.background(ProjectWindowSaveBridge(saveCoordinator: saves))
		.onCommand(#selector(NSDocument.save(_:))) { commandContext.save() }
        .onCommand(#selector(NSDocument.saveAs(_:))) { commandContext.save(as: true) }
        .sheet(isPresented: $saves.isConfirmingClose, onDismiss: saves.closeConfirmationDismissed) {
            ClipCloseConfirmation(saves: saves)
        }
        .applicationMessage(saves.presentedError.map {
            ApplicationMessageDescriptor(title: "Clip Could Not Be Saved", message: $0.message)
        }) { saves.presentedError = nil }
        .onChange(of: viewModel.audioPreviewSegments) { captureEdits() }
        .onChange(of: viewModel.inMarker) { captureEdits() }
        .onChange(of: viewModel.outMarker) { captureEdits() }
        .onChange(of: viewModel.standaloneMix) { captureEdits() }
        .clipPreparationSheet(
            mediaPreparationOperation,
            outcome: viewModel.mediaPreparationOutcome,
            completionPending: viewModel.isPreparingMedia,
            dismissed: loadingPresentation.dismissed
        )
        .onChange(of: viewModel.isPreparingMedia, initial: true) { _, preparing in
            if preparing { loadingPresentation.begin() }
            else { loadingPresentation.finish() }
        }
		.modifier(ClipProjectProgress(context: commandContext, cancel: { creationTask?.cancel() },
			present: finishProjectPresentation))
        .task(id: viewModel.hasMedia) { await prepareEffects() }
        .onDisappear {
            effects?.preview.reset()
            viewModel.preparePlayback = nil
            loadingPresentation.finish()
            creationTask?.cancel()
            resourceAccess?.end()
        }
        .onExitCommand {
            commandContext.close()
        }
        .navigationTitle("\(saves.projectURL?.deletingPathExtension().lastPathComponent ?? document.project.name) (\(editorName))")
        .onAppear {
            commandContext.saveCoordinator = saves
            commandContext.captureEdits = captureEdits
            saves.onWindowCloseRequested { [weak commandContext] in commandContext?.close() }
            guard loadedRequestID != document.project.id else {
                resourceAccess?.begin()
                return
            }
            loadedRequestID = document.project.id
            loadingPresentation.finish()
            readyAnnouncement = ClipReadyAnnouncementPolicy()
            loadClip()
            commandContext.configureCreateAction(createProject)
            viewModel.configureCreateProjectFromClipAction {
                commandContext.createProject()
            }
        }
        .applicationMessage(viewModel.mediaOpenErrorMessage.map {
            ApplicationMessageDescriptor(title: "Clip Could Not Be Opened", message: $0)
        }) {
            viewModel.dismissMediaOpenError()
            needsRelink = true
        }
        .applicationMessage(commandContext.creationError.map {
            ApplicationMessageDescriptor(title: "Project Could Not Be Created", message: $0)
        }) {
            commandContext.creationError = nil
        }
    }

    private func captureEdits() {
        guard viewModel.hasMedia, var file = document.project.cuttingBoard else { return }
        viewModel.updateCuttingBoardFile(&file, effects: effects?.context.filters ?? file.effects)
        if file != document.project.cuttingBoard { document.project.cuttingBoard = file }
    }

    private func loadClip(source replacement: URL? = nil) {
        guard let file = document.project.cuttingBoard,
              let url = replacement ?? file.source.resolve(folder: saves.projectURL?.deletingLastPathComponent()) else {
            needsRelink = true
            return
        }
        let access = SecurityScopedResourceAccess(url: url)
        access.begin()
        resourceAccess?.end()
        resourceAccess = access
        needsRelink = false
        viewModel.load(url: url, sourceSegments: file.segments?.map { SourceSegment(sourceRange: $0) }, initialInMarker: file.inPoint,
            initialOutMarker: file.outPoint, restoringClipFile: true,
            relinkingOriginalFilename: replacement == nil ? nil : URL(fileURLWithPath: file.source.originalPath).lastPathComponent,
            initialStandaloneMix: file.audioMix ?? .neutral, loaded: {
                if replacement != nil {
                    let request = ExternalMediaOpenRequest(url: url)
                    document.project.cuttingBoard?.source = MediaFileReference(originalPath: url.path, bookmarkData: request.bookmarkData)
                }
            })
    }

    private func relink() {
        guard let window = saves.attachedWindow else { return }
        let panel = NSOpenPanel()
        panel.title = "Relink Clip Media"
        ClipOpenFilter.media.configure(panel)
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { loadClip(source: url) }
        }
    }

    private func prepareEffects() async {
        effectsError = nil
        guard viewModel.hasMedia else {
            effects?.preview.reset()
            effects = nil
            viewModel.preparePlayback = nil
            return
        }
        do {
            let session: StandaloneClipEffects
            if let effects { session = effects }
            else {
                let asset = try await viewModel.standaloneSourceRecord()
                try Task.checkCancellation()
                session = StandaloneClipEffects(asset: asset, model: viewModel)
                session.context.filters = document.project.cuttingBoard?.effects ?? []
            }
            effects = session
            viewModel.preparePlayback = { [weak session] in session?.refresh() ?? false }
            session.refresh()
        } catch {
            guard !Task.isCancelled else { return }
            effectsError = "Clip effects could not be opened. \(error.localizedDescription)"
        }
    }

	private func createProject() {
		captureEdits()
		commandContext.beginTransfer(from: document.project.cuttingBoard)
		let filters = effects?.context.filters ?? []
        creationTask = Task { @MainActor in
            do {
                let project = try await viewModel.makeProjectFromCurrentClip(filters: filters)
                try Task.checkCancellation()
				commandContext.finishCreatingProject(.ready(project))
			} catch {
				commandContext.finishCreatingProject(Task.isCancelled || error is CancellationError
					? .cancelled : .failed(error.localizedDescription))
			}
        }
    }

    private func announceClipReady() {
        guard windowActivity == .key, let application = NSApp, application.isActive,
              let window = application.keyWindow, window.attachedSheet == nil,
              !AudioCaptureSession.suppressesAnnouncements,
              let announcement = readyAnnouncement.announcement(
                ready: viewModel.hasMedia && viewModel.duration > 0 && !viewModel.isPreparingMedia &&
                    !loadingPresentation.isPresented,
                outcome: viewModel.mediaPreparationOutcome
              ) else { return }
        ClipLoadingSpeech.post(announcement)
    }

	private func finishProjectPresentation(_ project: TrimatoProject) {
        SingleProjectCoordinator.prepareForReplacement { allowed in
            guard allowed else { return }
			let destination = ProjectDocument(project: project, isExplicitlySaved: false)
			commandContext.transfer(to: destination)
			newDocument { destination }
        }
    }

    private var editorName: String {
        guard viewModel.hasMedia else { return "Cutting Board" }
        return ClipEditorMediaKind.name(hasVideo: viewModel.hasVideo)
    }

    private var mediaPreparationOperation: OperationProgress? {
        guard viewModel.isPreparingMedia, loadingPresentation.isPresented else { return nil }
        return .clipLoading(progress: viewModel.mediaProgress, stage: viewModel.mediaStatus,
                            cancel: viewModel.cancelMediaLoad)
    }
}

private struct ClipCloseConfirmation: View {
    @ObservedObject var saves: ProjectWindowSaveCoordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save changes to \(saves.projectName)?").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            HStack {
                Button("Discard Changes", role: .destructive) { saves.chooseCloseDecision(.discard) }
                Spacer()
                Button("Keep Editing") { saves.chooseCloseDecision(.cancel) }.keyboardShortcut(.defaultAction)
                Button("Save") { saves.chooseCloseDecision(.save) }
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(width: 460)
        .onExitCommand { saves.chooseCloseDecision(.cancel) }
    }
}
