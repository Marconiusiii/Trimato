import AppKit
import SwiftUI

nonisolated enum ProjectSourceDeletionConfirmation {
    static let title = "Delete Media?"

	static func message(clipName: String, timelineUseCount: Int, linkedFreezeFrameCount: Int = 0) -> String {
		if linkedFreezeFrameCount > 0 {
			let frames = linkedFreezeFrameCount == 1 ? "the linked Freeze Frame" : "\(linkedFreezeFrameCount) linked Freeze Frames"
			return "Remove \(clipName) from the project? This also removes its timeline clips, \(frames), and their transitions. This can be undone."
		}
        if timelineUseCount == 0 {
            return "Remove \(clipName) from the project? The file stays in Finder. This can be undone."
        }
        let uses = timelineUseCount == 1 ? "1 timeline clip" : "\(timelineUseCount) timeline clips"
        return "\(clipName) is used by \(uses). Deleting it from the project will also remove those timeline clips and their transitions. The file stays in Finder. This can be undone."
    }
}

nonisolated enum ProjectSourceDeletionFocus {
    static func target(
        afterDeleting assetID: UUID,
        from assets: [MediaAssetRecord],
        projectID: UUID
    ) -> ProjectSourceItemID {
        guard let index = assets.firstIndex(where: { $0.id == assetID }) else {
            return .clips(projectID)
        }
        if assets.indices.contains(index + 1) { return .asset(assets[index + 1].id) }
        if index > assets.startIndex { return .asset(assets[index - 1].id) }
        return .clips(projectID)
    }
}

nonisolated struct ProjectSourceFocusRequest: Equatable, Sendable {
    var target: ProjectSourceItemID?
    var revision = 0

	func destination(in hierarchy: ProjectSourceItem, projectID: UUID) -> ProjectSourceItemID? {
		guard let target else { return nil }
		return hierarchy.item(withID: target) == nil ? .clips(projectID) : target
	}
}

struct ProjectBrowserView: View {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @State private var availableWidth: CGFloat = 260
    @Environment(\.controlActiveState) private var windowActivity
    @ObservedObject var controller: ProjectController
    let openClipEditor: (EditorSelection) -> Void
    let workspacePaneLinks: Namespace.ID
    let initialImportFocusRequest: Int
    @State private var sourceSelection: ProjectSourceItemID?
    @State private var showingNewFolder = false
    @State private var folderName = ""
    @State private var folderBeingRenamed: ProjectFolder?
    @State private var renamedFolderName = ""
    @State private var assetPendingDeletion: MediaAssetRecord?
    @State private var cancelledDeletionFocusID: UUID?
    @State private var newTrackRequest: NewTrackFromSourceRequest?
    @State private var newTrackSourceFocusTarget: ProjectSourceItemID?
    @State private var newTrackTimelineFocusTarget: TimelineElementSelection?
    @State private var handledInitialImportFocusRequest = 0
    @FocusState private var importFilesHasKeyboardFocus: Bool

    init(
        controller: ProjectController,
        openClipEditor: @escaping (EditorSelection) -> Void,
        workspacePaneLinks: Namespace.ID,
        initialImportFocusRequest: Int
    ) {
        self.controller = controller
        self.openClipEditor = openClipEditor
        self.workspacePaneLinks = workspacePaneLinks
        self.initialImportFocusRequest = initialImportFocusRequest
        _sourceSelection = State(initialValue: .timeline(controller.project.id))
    }

    private var importControlsLayout: AnyLayout {
        availableWidth - 2 * EditorTheme.paneInset >= 350 * textSize.scale ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Project")
                .editorFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLinkedGroup(id: "workspace-panes", in: workspacePaneLinks)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, EditorTheme.paneInset)
                .padding(.vertical, 6)
                .background(EditorTheme.raisedSurface)

            Divider()

            importControlsLayout {
                sourceImportControls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, EditorTheme.paneInset)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            ProjectSourceOutlineView(
                controller: controller,
                selection: $sourceSelection,
                openClipEditor: openClipEditor,
                requestNewFolder: { showingNewFolder = true },
                requestRenameFolder: beginRenamingFolder,
                requestDeleteAsset: beginDeletingAsset,
                requestNewTrack: beginNewTrackFromSource,
                focusRequest: controller.projectSourceFocusRequest
            )

            Divider()

            HStack {
                sourceActions
                    .disabled(!hasSourceActions)
                Spacer()
            }
            .padding(.horizontal, EditorTheme.paneInset)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .sheet(isPresented: $showingNewFolder) {
            folderEditor(
                title: "New Project Folder",
                fieldValue: $folderName,
                primaryTitle: "Create",
                cancel: { showingNewFolder = false }
            ) {
                controller.createFolder(named: folderName)
                folderName = ""
                showingNewFolder = false
            }
        }
        .sheet(item: $folderBeingRenamed) { folder in
            folderEditor(
                title: "Rename Project Folder",
                fieldValue: $renamedFolderName,
                primaryTitle: "Rename",
                cancel: { folderBeingRenamed = nil }
            ) {
                controller.renameFolder(folder.id, to: renamedFolderName)
                folderBeingRenamed = nil
            }
        }
        .sheet(item: $newTrackRequest, onDismiss: newTrackSheetDismissed) { request in
            if let asset = controller.project.asset(id: request.assetID) {
                NewTrackFromSourceView(
                    kind: request.kind,
                    suggestedTrackName: request.kind.suggestedTrackName(
                        sourceName: asset.name,
                        sourceHasVideo: asset.hasVideo
                    ),
                    presentedError: $controller.presentedError,
                    create: { name in
                        createNewTrackFromSource(request, asset: asset, name: name)
                    },
                    close: { newTrackRequest = nil }
                )
            }
        }
        .sheet(item: $assetPendingDeletion, onDismiss: restoreCancelledDeletionFocus) { asset in
            ConfirmationView(
                title: ProjectSourceDeletionConfirmation.title,
                message: ProjectSourceDeletionConfirmation.message(
                    clipName: asset.name,
					timelineUseCount: controller.project.sourceAssetTimelineUseCount(asset.id),
					linkedFreezeFrameCount: controller.project.freezeFrameClipIDs(linkedToSilenceSource: asset.id).count
                ),
                confirmTitle: "Delete Media",
                cancel: cancelAssetDeletion,
                confirm: confirmAssetDeletion
            )
        }
        .task(id: initialImportEntryAvailable) {
            guard initialImportEntryAvailable else { return }
            await Task.yield()
            guard !Task.isCancelled, initialImportEntryAvailable else { return }
            enterInitialImportControl()
        }
        .onChange(of: importFilesHasKeyboardFocus) { _, focused in
            if focused {
				controller.finishCaptionAnnouncement()
                controller.confirmInitialWorkspaceEntry(.importFiles, isKeyboardDestination: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { event in
            guard let window = event.object as? NSWindow,
                  window === controller.projectSaveCoordinator?.attachedWindow else { return }
            Task { @MainActor in
                await Task.yield()
                enterInitialImportControl()
            }
        }
        .onChange(of: initialImportFocusRequest, initial: true) {
            focusImportFilesIfRequested()
        }
        .onChange(of: controller.workspaceFocusRequest) { _, request in
            guard request.pane == .project, controller.acceptsWorkspaceCommands else { return }
            if controller.project.media.isEmpty {
                importFilesHasKeyboardFocus = true
            } else {
                controller.requestProjectSourceFocus(to: sourceSelection ?? .clips(controller.project.id))
            }
        }
    }

    @ViewBuilder
    private var sourceImportControls: some View {
        Button { controller.importFiles() } label: { Text("Import Files\u{2026}").editorFont(.body) }
            .focused($importFilesHasKeyboardFocus)
		Button { controller.chooseImageSequence() } label: { Text("Import Image Sequence…").editorFont(.body) }
			.disabled(!controller.canImportImageSequence)
        Button { showingNewFolder = true } label: { Text("New Folder").editorFont(.body) }
    }

    private func enterInitialImportControl() {
        guard initialImportEntryAvailable else { return }
        if importFilesHasKeyboardFocus {
            controller.confirmInitialWorkspaceEntry(.importFiles, isKeyboardDestination: true)
        } else {
            importFilesHasKeyboardFocus = true
        }
    }

    private var initialImportEntryAvailable: Bool {
        windowActivity == .key && controller.openingEntry.pendingTarget == .importFiles &&
            controller.canEnterInitialWorkspace
    }

    private func focusImportFilesIfRequested() {
        guard initialImportFocusRequest > handledInitialImportFocusRequest else { return }
        handledInitialImportFocusRequest = initialImportFocusRequest
        Task { @MainActor in
            await Task.yield()
			if importFilesHasKeyboardFocus { controller.finishCaptionAnnouncement() }
			else { importFilesHasKeyboardFocus = true }
        }
    }

    private var hasSourceActions: Bool {
        switch sourceSelection {
        case .asset: true
        case .folder(let id): controller.project.folders.contains { $0.id == id }
        case .project, .timeline, .clips, .generators, .none: false
        }
    }

    @ViewBuilder
    private var sourceActions: some View {
        Menu("Actions") {
            switch sourceSelection {
            case .folder(let id):
                if controller.project.folders.contains(where: { $0.id == id }) {
                    Button("Import Clips into Folder\u{2026}") { controller.importFiles(into: id) }
                    Button("Rename Folder\u{2026}") {
                        beginRenamingFolder(id)
                    }
                    Button("Remove Folder") { controller.removeFolder(id) }
                }
            case .asset(let id):
				if let source = controller.project.captionSource(id) {
					Button(source.actionTitle) { controller.activateCaptionSource(id) }
					if controller.canShowInFinder(id) {
						Button("Show in Finder") { controller.showInFinder(id) }
					}
					if source.trackID != nil {
						Button("Detach from Source") { controller.detachCaptionSource(id) }
					}
					Button("Relink Caption File…") { controller.relinkCaptionSource(id) }
					Button("Remove Caption File", role: .destructive) { controller.removeCaptionSource(id) }
				} else {
					Button("Open Cutting Board") { openClipEditor(.asset(id)) }
					if controller.canShowInFinder(id) {
						Button("Show in Finder") { controller.showInFinder(id) }
					}
					Divider()
					ForEach(PlacementAction.allCases) { placement in
						Button(placement.title) {
							guard let asset = controller.project.asset(id: id) else { return }
							controller.place(placement, editing: .asset(id), segments: asset.sourceEdit)
						}
					}
					if let asset = controller.project.asset(id: id) {
						Divider()
						ForEach(trackPlacementActions) { placement in
							Menu("\(placement.title) to Track") {
								ForEach(compatibleTracks(for: asset)) { track in
									Button(track.name) {
										place(asset, action: placement, on: track)
									}
								}
							}
							.disabled(compatibleTracks(for: asset).isEmpty)
						}
						Divider()
						ForEach(NewTrackSourceKind.availableKinds(
							hasVideo: asset.hasVideo,
							hasAudio: asset.hasAudio
						)) { kind in
							Button(kind.commandTitle) {
								beginNewTrackFromSource(id, kind)
							}
						}
					}
					Divider()
					if controller.project.asset(id: id)?.generator == nil {
						Menu("Move Clip") {
							Button("Project Root") { controller.moveAsset(id, toFolder: nil) }
							ForEach(controller.project.folders) { folder in
								Button(folder.name) { controller.moveAsset(id, toFolder: folder.id) }
							}
						}
					}
					if let asset = controller.project.asset(id: id), asset.generator == nil {
						Button("Relink Media\u{2026}") {
							controller.selection = .asset(id)
							controller.relinkSelectedAsset()
						}
					}
					Divider()
					Button("Delete Media", role: .destructive) {
						beginDeletingAsset(id)
					}
				}
            case .project, .timeline, .clips, .generators, .none:
                Text("No Actions Available")
            }
        }
    }

    private func beginDeletingAsset(_ assetID: UUID) {
        guard let asset = controller.project.asset(id: assetID) else { return }
        sourceSelection = .asset(assetID)
        controller.selection = .asset(assetID)
        cancelledDeletionFocusID = assetID
        assetPendingDeletion = asset
    }

    private func cancelAssetDeletion() {
        assetPendingDeletion = nil
    }

    private func restoreCancelledDeletionFocus() {
        guard let id = cancelledDeletionFocusID else { return }
        cancelledDeletionFocusID = nil
        requestSourceFocus(.asset(id))
    }

    private func confirmAssetDeletion() {
        guard let asset = assetPendingDeletion else { return }
        let target = ProjectSourceItem.deletionFocus(afterDeleting: asset.id, in: controller.project)
        cancelledDeletionFocusID = nil
        assetPendingDeletion = nil
        sourceSelection = target
        controller.deleteSourceAsset(asset.id)
        requestSourceFocus(target)
    }

    private func requestSourceFocus(_ target: ProjectSourceItemID) {
        controller.requestProjectSourceFocus(to: target)
    }

    private func beginNewTrackFromSource(_ assetID: UUID, _ kind: NewTrackSourceKind) {
        guard controller.project.asset(id: assetID) != nil else { return }
        let sourceTarget = ProjectSourceItemID.asset(assetID)
        sourceSelection = sourceTarget
        controller.selection = .asset(assetID)
        newTrackSourceFocusTarget = sourceTarget
        newTrackTimelineFocusTarget = nil
        newTrackRequest = NewTrackFromSourceRequest(assetID: assetID, kind: kind)
    }

    private func createNewTrackFromSource(
        _ request: NewTrackFromSourceRequest,
        asset: MediaAssetRecord,
        name: String
    ) -> Bool {
        do {
            let result = try controller.createTrackAndPlaceThrowing(
                .append,
                editing: .asset(request.assetID),
                segments: asset.sourceEdit,
                trackKind: request.kind.trackKind,
                trackName: name,
                audioSettings: nil
            )
            newTrackTimelineFocusTarget = .clip(result.clipID)
            return true
        } catch {
            controller.presentedError = ProjectPresentedError(
                title: "Track Could Not Be Created",
                message: error.localizedDescription
            )
            return false
        }
    }

    private func newTrackSheetDismissed() {
        if let target = newTrackTimelineFocusTarget {
            controller.requestTimelineFocusRestore(to: target)
        } else if let target = newTrackSourceFocusTarget {
            requestSourceFocus(target)
        }
        newTrackTimelineFocusTarget = nil
        newTrackSourceFocusTarget = nil
    }

    private func folderEditor(
        title: String,
        fieldValue: Binding<String>,
        primaryTitle: String,
        cancel: @escaping () -> Void,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .editorFont(.headline)
            LabeledContent("Folder Name") {
                TextField("Folder Name", text: fieldValue, prompt: Text(""))
                    .labelsHidden()
            }
            NativeModalActions(
                primaryTitle: primaryTitle,
                primaryEnabled: !fieldValue.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                cancel: cancel,
                primary: action
            )
        }
        .padding(20)
        .frame(width: 360)
    }

    private func beginRenamingFolder(_ id: UUID) {
        guard let folder = controller.project.folders.first(where: { $0.id == id }) else { return }
        folderBeingRenamed = folder
        renamedFolderName = folder.name
    }

    private var trackPlacementActions: [PlacementAction] {
        [.append, .insert, .replaceRemainder]
    }

    private func compatibleTracks(for asset: MediaAssetRecord) -> [TimelineTrack] {
        controller.project.orderedTimelineTracks.filter { track in
            (track.kind == .video && asset.hasVideo) || (track.kind == .audio && asset.hasAudio)
        }
    }

    private func place(_ asset: MediaAssetRecord, action: PlacementAction, on track: TimelineTrack) {
        guard let clipID = controller.place(
            action,
            editing: .asset(asset.id),
            segments: asset.sourceEdit,
            onTrack: track.id
        ) else { return }
        controller.requestTimelineFocusRestore(to: .clip(clipID))
    }
}
