import AppKit
import AVFoundation
import Combine
import SwiftUI

nonisolated enum ClipEditorMediaKind {
    static func name(hasVideo: Bool) -> String {
        hasVideo ? "Video Cutting Board" : "Audio Cutting Board"
    }

	static func editsVideo(asset: MediaAssetRecord?, selection: EditorSelection, project: TrimatoProject) -> Bool {
		if case .timelineClip(let id) = selection,
		   let track = project.tracks.first(where: { $0.clips.contains { $0.id == id } }) {
			return track.kind == .video
		}
		return asset?.hasVideo == true
	}

	static func name(asset: MediaAssetRecord, selection: EditorSelection, project: TrimatoProject) -> String {
		if asset.image != nil { return "Image Cutting Board" }
		return name(hasVideo: editsVideo(asset: asset, selection: selection, project: project))
	}

	static func openTitle(clipID: UUID, project: TrimatoProject, opensGroup: Bool) -> String {
		if opensGroup { return "Open Clips Cutting Board" }
		guard let clip = project.timelineClip(id: clipID), let asset = project.asset(id: clip.assetID) else {
			return "Open Cutting Board"
		}
		return "Open \(name(asset: asset, selection: .timelineClip(clipID), project: project))"
	}
}

nonisolated enum ClipEditorLayout {
	static func minimumVideoContentHeight(textSize: InterfaceTextSize, hasAudio: Bool) -> CGFloat {
		let waveformExportHeight: CGFloat = hasAudio ? 32 : 0
		return 660 + (textSize.scale - 1) * 120 + waveformExportHeight
	}

    static func fitting(_ frame: CGRect, in visibleFrame: CGRect) -> CGRect {
        let width = min(frame.width, visibleFrame.width)
        let height = min(frame.height, visibleFrame.height)
        return CGRect(x: min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width),
                      y: min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - height),
                      width: width, height: height)
    }
}

enum ClipEditorPlacementCommand: CaseIterable, Identifiable {
    case update, append, appendToTrack, insert, insertToTrack, overwrite, overwriteOnTrack
    case insertOnTopWithAudio, insertOnTopOverAudio

    var id: Self { self }
    var title: String {
        switch self {
        case .update: "Update Clip"
        case .append: PlacementAction.append.title
        case .appendToTrack: "Append to Track…"
        case .insert: PlacementAction.insert.title
        case .insertToTrack: "Insert on Track…"
        case .overwrite: PlacementAction.replaceRemainder.title
        case .overwriteOnTrack: "Insert and Replace on Track…"
        case .insertOnTopWithAudio: PlacementAction.cutawaySourceAudio.title
        case .insertOnTopOverAudio: PlacementAction.cutawayPrimaryAudio.title
        }
    }
    var key: KeyEquivalent {
        switch self {
        case .update: "u"
        case .append, .appendToTrack: "e"
        case .insert, .insertToTrack: "w"
        case .overwrite, .overwriteOnTrack: "d"
        case .insertOnTopWithAudio, .insertOnTopOverAudio: "q"
        }
    }
    var modifiers: EventModifiers {
        switch self {
        case .update: .command
        case .appendToTrack, .insertToTrack, .overwriteOnTrack, .insertOnTopOverAudio: .option
        default: []
        }
    }
}

enum ClipEditorCloseDecision {
    case update
    case discard
    case cancel
}

/// AppKit Cutting Board windows live outside a SwiftUI document scene. Publish their
/// native key-window owner explicitly so the app menu does not depend on a child
/// popup or a SwiftUI focused value crossing that scene boundary.
@MainActor
final class ClipEditorCommandRouter: ObservableObject {
    static let shared = ClipEditorCommandRouter()
    @Published private(set) var activeContext: ClipPlacementCommandContext?
    private var changes: AnyCancellable?
    private let players = NSHashTable<VideoPlayerViewModel>.weakObjects()
    private var windowChanges: AnyCancellable?

    init() {
        windowChanges = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var activePlayer: VideoPlayerViewModel? {
        players.allObjects.first { $0.isActiveCuttingBoard }
    }

    func registerPlayer(_ player: VideoPlayerViewModel) {
        players.add(player)
        objectWillChange.send()
    }

    func isAvailable(_ command: ClipEditorPlacementCommand) -> Bool {
        guard let context = activeContext, context.isKeyWindow, context.hostWindow?.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if command == .update { return context.canUpdate }
        guard context.canPlace else { return false }
        if command == .insertOnTopWithAudio || command == .insertOnTopOverAudio {
            return context.editsVideo && context.imageDraft == nil
        }
		if context.imageDraft != nil, [.append, .insert, .overwrite].contains(command) {
			return context.hasImageDestination
		}
		return true
	}

    func perform(_ command: ClipEditorPlacementCommand) {
        guard isAvailable(command), let context = activeContext else { return }
        switch command {
        case .update: context.performUpdate()
        case .append: context.place(.append)
        case .appendToTrack: context.requestTrackPlacement(.append)
        case .insert: context.place(.insert)
        case .insertToTrack: context.requestTrackPlacement(.insert)
        case .overwrite: context.place(.replaceRemainder)
        case .overwriteOnTrack: context.requestTrackPlacement(.replaceRemainder)
        case .insertOnTopWithAudio: context.place(.cutawaySourceAudio)
        case .insertOnTopOverAudio: context.place(.cutawayPrimaryAudio)
        }
    }

    func activate(_ context: ClipPlacementCommandContext) {
        guard activeContext !== context else { return }
        activeContext = context
        changes = context.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func deactivate(_ context: ClipPlacementCommandContext) {
        guard activeContext === context else { return }
        changes = nil
        activeContext = nil
    }
}

@MainActor
final class ClipPlacementCommandContext: ObservableObject {
	weak var captionSession: ClipCaptionSession?
	weak var timelinePlayer: VideoPlayerViewModel?
	let openingTime: ProjectTime

	var editedClip: TimelineClip? {
		switch editSelection {
		case .timelineClip(let id), .cutaway(let id): return controller.project.timelineClip(id: id)
		default: return nil
		}
	}
	private func captions(for action: PlacementAction) -> [CaptionCue] {
		action == .append ? captionSession?.appendedCues(segments) ?? [] : []
	}
    let controller: ProjectController
    let editSelection: EditorSelection
    var editsVideo: Bool {
		ClipEditorMediaKind.editsVideo(asset: controller.asset(for: editSelection), selection: editSelection,
			project: controller.project)
    }

    @Published var imageDraft: ImageAppearance?
    @Published var imageSeconds = 5.0
	// A nil image destination is the explicit Create New Track choice.
	@Published private var selectedImageTrack: UUID?
	@Published var newImageTrackName = ""
	var imageTrackID: UUID? {
		get {
			guard let id = selectedImageTrack, controller.project.track(id: id)?.kind == .video else { return nil }
			return id
		}
		set {
			selectedImageTrack = newValue
			if newValue != nil { newImageTrackName = "" }
		}
	}

	var hasImageDestination: Bool {
		imageTrackID != nil || !newImageTrackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}
    @Published var imageSourceReady = false
    @Published var hasPendingImageInput = false
    var commitImageInput: (() -> Bool)?

    private var baselineImage: ImageAppearance?
    private var baselineImageSeconds = 5.0
    var imageChanged: Bool { imageDraft != baselineImage || imageSeconds != baselineImageSeconds }

    @Published private(set) var segments: [SourceSegment]
    @Published private(set) var isKeyWindow = false
    weak var hostWindow: NSWindow?
    @Published var presentedError: ProjectPresentedError?
    @Published var trackPlacementAction: PlacementAction?
    @Published var closeConfirmationRequested = false
    @Published private(set) var trackPlacementIsAudioOnly = false
    private var draft: ClipEditorDraft
    private var baselineAudioSettings: AudioClipSettings?
    @Published var audioSettings: AudioClipSettings?
    @Published var filters: [ClipFilter] = []
    @Published var effectsReady = true
    @Published var voiceWorkBusy = false
    private var baselineFilters: [ClipFilter] = []
    var closeDecisionHandler: ((ClipEditorCloseDecision) -> Void)?
    private var pendingCloseDecision: ClipEditorCloseDecision?
    private var closeReviewActive = false
    private var isOpening = false
    private var pendingPlacements: [PlacementAction] = []
    var placementFeedback: ((String) -> Void)?

    func beginOpening() { isOpening = true }

    func finishOpening() {
        guard isOpening else { return }
        isOpening = false
        let pending = pendingPlacements
        pendingPlacements = []
        for placement in pending { place(placement) }
    }

    func cancelPendingPlacements() {
        pendingPlacements = []
        isOpening = false
    }

    func prepareImageInput() -> Bool {
        commitImageInput?() ?? !hasPendingImageInput
    }

    private func confirmPlacement(_ placement: PlacementAction) {
        // Menu dispatch and the model update must finish before the result is spoken.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            if let placementFeedback { placementFeedback(placement.confirmation); return }
            guard let window = hostWindow, window.isKeyWindow else { return }
            NSAccessibility.post(element: window, notification: .announcementRequested,
                userInfo: [.announcement: placement.confirmation,
                           .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    init(
        controller: ProjectController,
        editSelection: EditorSelection,
        segments: [SourceSegment]
    ) {
		openingTime = controller.timelinePlayhead
        self.controller = controller
        self.editSelection = editSelection
        self.segments = segments
        draft = ClipEditorDraft(segments: segments)
        if let source = controller.asset(for: editSelection), let appearance = source.image {
            let clip: TimelineClip? = if case .timelineClip(let id) = editSelection { controller.project.timelineClip(id: id) } else { nil }
            imageDraft = clip?.imageAppearance ?? appearance
            baselineImage = imageDraft
            imageSeconds = clip?.duration.seconds ?? source.duration.seconds
            baselineImageSeconds = imageSeconds
			selectedImageTrack = controller.activeTimelineTrack.flatMap { $0.kind == .video ? $0.id : nil }
                ?? controller.project.orderedTimelineTracks.first { $0.kind == .video }?.id
        }
        if case .timelineClip(let id) = editSelection,
           controller.project.tracks.contains(where: { $0.kind == .audio && $0.clips.contains { $0.id == id } }) {
            let settings = controller.project.timelineClip(id: id)?.audioSettings ?? .neutral
            baselineAudioSettings = settings
            audioSettings = settings
        } else if let asset = controller.asset(for: editSelection), asset.hasAudio, !asset.hasVideo {
            baselineAudioSettings = .neutral
            audioSettings = .neutral
        } else {
            baselineAudioSettings = nil
            audioSettings = nil
        }
        let clipID: UUID?
        switch editSelection {
        case .timelineClip(let id), .cutaway(let id): clipID = id
        default: clipID = nil
        }
        filters = clipID.flatMap { controller.project.timelineClip(id: $0)?.filters } ?? []
        if let audioSettings {
            let normalized = Self.mainEqualizer(audio: audioSettings, filters: filters)
            self.audioSettings = normalized.0
            baselineAudioSettings = normalized.0
            filters = normalized.1
        }
        baselineFilters = filters
    }

    // Represent legacy EQ in the effects table without applying it twice.
    static func mainEqualizer(audio: AudioClipSettings, filters: [ClipFilter]) -> (AudioClipSettings, [ClipFilter]) {
        guard var tone = ClipFilter.legacyTone(audio) else { return (audio, filters) }
        // A stable migration identity keeps refreshing an unchanged draft clean.
        tone.isPostProcessingEqualizer = true
        tone.id = UUID(uuidString: "6E66DDC0-B06A-4315-A07F-F8718A49B4EC")!
        var settings = audio
        settings.clearEqualizer()
        return (settings, [tone] + filters)
    }

    var canPlace: Bool {
        !segments.isEmpty && (imageDraft == nil || imageSourceReady)
    }

    var isTimelineEntry: Bool {
        switch editSelection {
        case .timelineClip, .cutaway: true
        case .asset, .transition, .track, .project: false
        }
    }

    var hasUncommittedChanges: Bool {
        isTimelineEntry && (hasPendingImageInput || imageChanged || draft.hasChanges || audioSettings != baselineAudioSettings || filters != baselineFilters)
    }

    var canUpdate: Bool {
        hasUncommittedChanges && !segments.isEmpty
    }

    var hasPendingQuitChanges: Bool {
        if imageDraft != nil { return hasUncommittedChanges }
        return hasUncommittedChanges || audioSettings != baselineAudioSettings || filters != baselineFilters
    }

    func refreshCommittedEffects() {
        guard isTimelineEntry, !hasUncommittedChanges else { return }
        let id: UUID
        switch editSelection {
        case .timelineClip(let clipID), .cutaway(let clipID): id = clipID
        default: return
        }
        guard let clip = controller.project.timelineClip(id: id) else { return }
        var refreshed = clip.filters
        if audioSettings != nil {
            let normalized = Self.mainEqualizer(audio: clip.audioSettings, filters: refreshed)
            if audioSettings != normalized.0 { audioSettings = normalized.0 }
            baselineAudioSettings = normalized.0
            refreshed = normalized.1
        }
        if filters != refreshed { filters = refreshed }
        baselineFilters = refreshed
    }

    func acceptExternalGeneratorUpdate() {
        guard let segments = controller.segments(for: editSelection) else { return }
        self.segments = segments
        draft = ClipEditorDraft(segments: segments)
    }

    func setSegments(_ segments: [SourceSegment]) {
        guard !segments.isEmpty else {
            self.segments = []
            draft.replace(with: [])
            return
        }
        self.segments = segments
        draft.replace(with: segments)
    }

    func place(_ placement: PlacementAction) {
        guard canPlace else { return }
        if isOpening {
            pendingPlacements.append(placement)
            return
        }
        _ = place(placement, onTrack: nil)
    }

    @discardableResult
    func place(_ placement: PlacementAction, onTrack trackID: UUID?) -> UUID? {
        guard !segments.isEmpty else {
            presentPlacementError(
                placement,
                trackID: trackID,
                message: ProjectTimelineError.emptyIncomingClip.localizedDescription
            )
            return nil
        }
        if imageDraft != nil {
			if trackID == nil, imageTrackID == nil {
				guard hasImageDestination else { return nil }
				return createTrackAndPlace(placement, kind: .video, name: newImageTrackName)
			}
			guard imageSourceReady, prepareImageInput(), let imageDraft else { return nil }
            guard let destination = trackID ?? imageTrackID,
                  controller.project.track(id: destination)?.kind == .video else {
                presentPlacementError(placement, trackID: trackID,
                    message: "Choose a video track before placing the image.")
                return nil
            }
            do {
                let clipID = try controller.placeImage(editing: editSelection, settings: imageDraft,
                    seconds: imageSeconds, placement: placement, trackID: destination)
				if trackPlacementAction != nil { dismissTrackPlacement() }
				confirmPlacement(placement)
                return clipID
            } catch {
                presentPlacementError(placement, trackID: destination, message: error.localizedDescription)
                return nil
            }
        }
        do {
            let placedID: UUID
            let destination = trackID ?? (!editsVideo ? controller.project.tracks.first(where: { track in
                guard case .timelineClip(let id) = editSelection else { return false }
                return track.kind == .audio && track.clips.contains { $0.id == id }
            })?.id : nil)
            if let trackID = destination {
                placedID = try controller.placeThrowing(
                    placement,
                    editing: editSelection,
                    segments: segments,
                    onTrack: trackID, audioSettings: audioSettings, filters: filters, captions: captions(for: placement), announcesConfirmation: false
                )
            } else {
                placedID = try controller.placeThrowing(
                    placement,
                    editing: editSelection,
                    segments: segments, audioSettings: audioSettings, filters: filters, captions: captions(for: placement), announcesConfirmation: false
                )
            }

            confirmPlacement(placement)
            return placedID
        } catch {
            presentPlacementError(placement, trackID: trackID, message: error.localizedDescription)
            return nil
        }
    }

    func requestTrackPlacement(_ placement: PlacementAction) {
        guard canPlace else { return }
        trackPlacementIsAudioOnly = !editsVideo
        trackPlacementAction = placement
    }

    func requestAudioOnlyTrackPlacement(_ placement: PlacementAction) {
        guard canPlace else { return }
        trackPlacementIsAudioOnly = true
        trackPlacementAction = placement
    }

    func dismissTrackPlacement() {
        trackPlacementAction = nil
        trackPlacementIsAudioOnly = false
    }

    @discardableResult
    func createTrackAndPlace(
        _ placement: PlacementAction,
        kind: TimelineTrackKind,
        name: String
    ) -> UUID? {
        guard !segments.isEmpty else {
            presentPlacementError(
                placement,
                trackID: nil,
                message: ProjectTimelineError.emptyIncomingClip.localizedDescription
            )
            return nil
        }
        if imageDraft != nil {
            guard imageSourceReady, prepareImageInput(), let imageDraft else { return nil }
            do {
                try StillImageRenderer.validate(seconds: imageSeconds, settings: imageDraft)
                let range = ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: imageSeconds))
                let result = try controller.createTrackAndPlaceThrowing(
                    placement, editing: editSelection, segments: [SourceSegment(sourceRange: range)],
                    trackKind: kind, trackName: name, audioSettings: nil,
                    imageSettings: imageDraft, announcesConfirmation: false
                )
                imageTrackID = result.trackID
				if trackPlacementAction != nil { dismissTrackPlacement() }
				confirmPlacement(placement)
                return result.clipID
            } catch {
                presentPlacementError(placement, trackID: nil, message: error.localizedDescription)
                return nil
            }
        }
        do {
            return try controller.createTrackAndPlaceThrowing(
                placement,
                editing: editSelection,
                segments: segments,
                trackKind: kind,
                trackName: name,
                audioSettings: audioSettings, filters: filters, captions: captions(for: placement)
            ).clipID
        } catch {
            presentPlacementError(placement, trackID: nil, message: error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    func performUpdate() -> Bool {
        guard isTimelineEntry else { return false }
        if imageDraft != nil {
            guard prepareImageInput(), let imageDraft else { return false }
            do {
                try controller.updateImage(editing: editSelection, settings: imageDraft, seconds: imageSeconds)
                baselineImage = imageDraft; baselineImageSeconds = imageSeconds
                return true
            } catch { presentedError = ProjectPresentedError(title: "Could Not Update Image", message: error.localizedDescription); return false }
        }
        guard !segments.isEmpty else {
            presentedError = ProjectPresentedError(
                title: "Clip Could Not Be Updated",
                message: "Set a valid In and Out selection before updating the timeline clip."
            )
            return false
        }
        do {
            try controller.updateClipDraft(editSelection, segments: segments, audio: audioSettings, filters: filters)
            baselineAudioSettings = audioSettings
            baselineFilters = filters
            objectWillChange.send()
            draft.commit()
            return true
        } catch {
            presentedError = ProjectPresentedError(
                title: "Clip Could Not Be Updated",
                message: error.localizedDescription
            )
            return false
        }
    }

    var narrationTrack: TimelineTrack? {
        guard case .timelineClip(let id) = editSelection,
              controller.asset(for: editSelection)?.recordingPurpose.isNarration == true else { return nil }
        return controller.project.tracks.first { $0.kind == .audio && $0.clips.contains { $0.id == id } }
    }

    func validateVoice(_ voice: VoiceAdjustment) async throws {
        guard let asset = controller.asset(for: editSelection), let url = controller.resolveURL(for: asset) else {
            throw AudioCaptureError.message("Relink this recording before adjusting its voice.")
        }
        var audio = audioSettings ?? .neutral
        audio.voice = voice
        let output = try await ClipFilterRenderer.render(source: url, filters: filters, audio: true,
            duration: asset.duration.seconds, segments: segments, audioSettings: audio)
        try? FileManager.default.removeItem(at: output)
        try Task.checkCancellation()
    }

    func applyVoiceToTrack(_ voice: VoiceAdjustment) async throws {
        guard let track = narrationTrack else { throw ProjectTimelineError.clipNotFound }
        try await controller.applyVoiceToTrack(track.id, settings: voice)
        baselineAudioSettings?.voice = voice
        audioSettings?.voice = voice
    }

    func voiceMixedPreview(filters proposedFilters: [ClipFilter]? = nil, audio proposedAudio: AudioClipSettings? = nil) async throws -> URL {
        guard case .timelineClip(let id) = editSelection else { throw ProjectTimelineError.clipNotFound }
        var project = controller.project
        try project.updateTrackClip(id: id, segments: segments)
        try project.setClipEffects(id: id, audio: proposedAudio ?? audioSettings, filters: proposedFilters ?? filters)
        guard let clip = project.timelineClip(id: id) else { throw ProjectTimelineError.clipNotFound }
        let result = try await ProjectCompositionBuilder.build(project: project, mediaURLs: controller.resolvedMediaURLs())
        defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
        guard result.spatialAudio == nil else {
            throw SpatialAudioError.unsupported("Voice processing previews are not supported for Spatial Audio yet.")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("trimato-voice-mix-\(UUID()).wav")
        do {
            try await AudioOnlyExporter.export(asset: result.composition, audioMix: result.audioMix,
                timeRange: CMTimeRange(start: clip.visibleTimelineStart.cmTime, duration: clip.visibleDuration.cmTime),
                format: .wav24, to: url, progress: { _ in })
            try Task.checkCancellation()
            return url
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    func resetAudioSettings() {
        audioSettings = .neutral
    }

    func setKeyWindow(_ isKeyWindow: Bool) {
        self.isKeyWindow = isKeyWindow
    }

    func requestCloseConfirmation() {
        guard !closeReviewActive else { return }
        closeReviewActive = true
        closeConfirmationRequested = true
    }

    func chooseCloseDecision(_ decision: ClipEditorCloseDecision) {
        pendingCloseDecision = decision
        closeConfirmationRequested = false
    }

    func completeCloseConfirmation() {
        guard closeReviewActive else { return }
        closeReviewActive = false
        let decision = pendingCloseDecision ?? .cancel
        pendingCloseDecision = nil
        closeDecisionHandler?(decision)
    }

    private func presentPlacementError(
        _ placement: PlacementAction,
        trackID: UUID?,
        message: String
    ) {
        let trackName = trackID.flatMap { controller.project.track(id: $0)?.name }
        let destination = trackName.map { " Destination track: \($0)." } ?? ""
        presentedError = ProjectPresentedError(
            title: placement.failureTitle,
            message: message + destination
        )
    }
}

struct ClipEditorSourceImageReturn {
    let assetID: UUID
    let navigation: WorkspaceFocusRequest

    @MainActor
    func finishIfReady(in controller: ProjectController, windowReady: Bool) -> Bool {
        // A newer navigation request supersedes a return that was still waiting.
        guard controller.workspaceNavigation == navigation,
              controller.project.asset(id: assetID)?.image != nil else { return true }
        guard windowReady else { return false }
		TimelineFocusDiagnostics.record("image-return project-source revision=\(navigation.revision)")
		controller.requestProjectSourceFocus(to: .asset(assetID))
        return true
    }
}

@MainActor
final class ClipEditorWindowCoordinator: ObservableObject {
    private let controller: ProjectController
    private var windows: [EditorSelection: ClipEditorWindowController] = [:]
    private final class Origin {
        enum Destination {
            case timelineClip(UUID)
            case sourceImage(ClipEditorSourceImageReturn)
        }
        let destination: Destination
        weak var window: NSWindow?
        init(_ destination: Destination, window: NSWindow) {
            self.destination = destination
            self.window = window
        }
    }
    private var origins: [EditorSelection: Origin] = [:]
    private var pendingReturn: Origin?
    private var closingAll = false

    init(controller: ProjectController) {
        self.controller = controller
    }

    func open(_ editSelection: EditorSelection) {
        origins[editSelection] = nil
        pendingReturn = nil
        openEditor(editSelection)
    }

    func openFromProjectSource(_ editSelection: EditorSelection) {
        guard case .asset(let id) = editSelection,
              controller.project.asset(id: id)?.image != nil,
              let window = controller.projectSaveCoordinator?.attachedWindow,
              window === NSApp.keyWindow else {
            open(editSelection)
            return
        }
        pendingReturn = nil
        let source = ClipEditorSourceImageReturn(assetID: id, navigation: controller.workspaceNavigation)
        origins[editSelection] = Origin(.sourceImage(source), window: window)
        openEditor(editSelection)
    }

    func openFromTimeline(_ editSelection: EditorSelection) {
        pendingReturn = nil
        if case .timelineClip(let id) = editSelection, let window = NSApp.keyWindow {
            origins[editSelection] = Origin(.timelineClip(id), window: window)
        }
        openEditor(editSelection)
    }

    func restorePendingProjectFocus(in window: NSWindow?) {
        guard let origin = pendingReturn, let window,
              origin.window === window, !closingAll else { return }
        let windowReady = window.isKeyWindow && window.attachedSheet == nil && controller.acceptsWorkspaceCommands
		TimelineFocusDiagnostics.record("cutting-board-return ready=\(windowReady) pane=\(controller.workspaceNavigation.pane) \(TimelineFocusDiagnostics.windowState(window))")
        switch origin.destination {
        case .timelineClip(let id):
            guard windowReady else { return }
            pendingReturn = nil
            controller.restoreTimelineClipAfterEditing(id: id)
        case .sourceImage(let source):
            if source.finishIfReady(in: controller, windowReady: windowReady) {
                pendingReturn = nil
            }
        }
    }

    private func openEditor(_ editSelection: EditorSelection) {
        TimelineFocusDiagnostics.record("clip-editor-open selection=\(editSelection) track=\(String(describing: controller.activeTimelineTrackID)) \(TimelineFocusDiagnostics.windowState(NSApp.keyWindow))")
        guard editSelection != .project,
              let asset = controller.asset(for: editSelection),
              let segments = controller.segments(for: editSelection) else { return }

        if let existing = windows[editSelection] {
            let context = existing.commandContext
			if let clip = context.editedClip, !context.hasPendingQuitChanges,
				let player = context.timelinePlayer,
				let opening = try? ClipEditorOpeningConfiguration.make(segments: segments, sourceDuration: asset.duration) {
				player.jump(to: opening.position(in: clip, at: controller.timelinePlayhead).seconds) { _ in }
			}
			existing.showAndFocus()
            return
        }

        let commandContext = ClipPlacementCommandContext(
            controller: controller,
            editSelection: editSelection,
            segments: segments
        )
        let rootView = ClipEditorWindowView(
            controller: controller,
            asset: asset,
            editSelection: editSelection,
            initialSegments: segments,
            commandContext: commandContext
        )
		let editorName = ClipEditorMediaKind.name(asset: asset, selection: editSelection, project: controller.project)
        let windowController = ClipEditorWindowController(
            title: "\(asset.name) (\(editorName))",
            rootView: rootView,
            commandContext: commandContext
        )
        windowController.onClose = { [weak self] in
            TimelineFocusDiagnostics.record("clip-editor-close selection=\(editSelection) \(TimelineFocusDiagnostics.windowState(NSApp.keyWindow))")
            #if DEBUG
            DispatchQueue.main.async {
                TimelineFocusDiagnostics.record("clip-editor-after-close selection=\(editSelection) \(TimelineFocusDiagnostics.windowState(NSApp.keyWindow))")
            }
            #endif
            guard let self else { return }
            let origin = origins.removeValue(forKey: editSelection)
            windows[editSelection] = nil
            if !closingAll, let origin {
                pendingReturn = origin
                Task { @MainActor [weak self, weak origin] in
                    guard let self, let origin, pendingReturn === origin else { return }
                    restorePendingProjectFocus(in: origin.window)
                }
            }
        }
        windows[editSelection] = windowController
        windowController.showAndFocus()
    }

    func requestCloseAll(completion: @escaping (Bool) -> Void) {
        closingAll = true
        pendingReturn = nil
        close(Array(windows.values), at: 0) { [weak self] result in
            self?.closingAll = false
            completion(result)
        }
    }

    private func close(
        _ windowControllers: [ClipEditorWindowController],
        at index: Int,
        completion: @escaping (Bool) -> Void
    ) {
        guard index < windowControllers.count else {
            completion(true)
            return
        }
        windowControllers[index].requestClose { [weak self] didClose in
            guard let self else {
                completion(false)
                return
            }
            guard didClose else {
                completion(false)
                return
            }
            self.close(windowControllers, at: index + 1, completion: completion)
        }
    }
}

@MainActor
final class ClipEditorWindowController: NSWindowController, NSWindowDelegate {
    let commandContext: ClipPlacementCommandContext
    var onClose: (() -> Void)?
    private var closeWasConfirmed = false
    private var pendingCloseCompletion: ((Bool) -> Void)?
    private var confirmedDecision: ClipEditorCloseDecision?
    private let quitDraftID = UUID()

    init<Content: View>(
        title: String,
        rootView: Content,
        commandContext: ClipPlacementCommandContext
    ) {
        self.commandContext = commandContext
        commandContext.beginOpening()
        let hostingController = NSHostingController(rootView: rootView.editorAppearance())
		let sizeToContent = commandContext.imageDraft != nil || commandContext.editsVideo
		let openingSize = NSSize(width: 900, height: 760)
		if sizeToContent {
			hostingController.sizingOptions = .minSize
		}
        let window = NSWindow(
			contentRect: NSRect(origin: .zero, size: openingSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentViewController = hostingController
        window.collectionBehavior.insert(.participatesInCycle)
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        window.isExcludedFromWindowsMenu = false
        window.isReleasedWhenClosed = false
		if sizeToContent {
			let minimum = window.contentMinSize
			window.setContentSize(NSSize(width: max(openingSize.width, minimum.width),
				height: max(openingSize.height, minimum.height)))
		} else {
			window.minSize = NSSize(width: 760, height: 620)
		}
        window.center()
        super.init(window: window)
        window.delegate = self
        commandContext.hostWindow = window
        commandContext.closeDecisionHandler = { [weak self] decision in
            self?.handleCloseDecision(decision)
        }
        commandContext.controller.quitEdits.register(quitDraftID, entry: .init(priority: 100,
            hasChanges: { [weak commandContext] in commandContext?.hasPendingQuitChanges == true },
            validate: { [weak commandContext] in
                guard let commandContext, !commandContext.segments.isEmpty else {
                    throw QuitDraftError(message: "Set a valid In and Out range in the cutting board before saving.")
                }
                if commandContext.imageDraft != nil {
                    guard commandContext.prepareImageInput(), let image = commandContext.imageDraft else {
                        throw QuitDraftError(message: commandContext.presentedError?.message ?? "Check the image settings before saving.")
                    }
                    try StillImageRenderer.validate(seconds: commandContext.imageSeconds, settings: image)
                    return
                }
                guard commandContext.isTimelineEntry else {
                    throw QuitDraftError(message: "Add the source clip to a track before saving its effects and audio settings.")
                }
            }, apply: { [weak commandContext] in
                guard let commandContext, commandContext.performUpdate() else {
                    throw QuitDraftError(message: commandContext?.presentedError?.message ?? "The clip could not be updated.")
                }
            }))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndFocus() {
        if let window, let screen = window.screen ?? NSScreen.main {
            window.setFrame(ClipEditorLayout.fitting(window.frame, in: screen.visibleFrame), display: false)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func requestClose(completion: @escaping (Bool) -> Void) {
        guard pendingCloseCompletion == nil, let window else {
            completion(false)
            return
        }
        // An editing sheet must resolve its own draft before a normal editor close.
        guard window.attachedSheet == nil else { completion(false); return }
        pendingCloseCompletion = completion
        // This is a coordinated close request, not a synthetic close-button action.
        // performClose can be ignored while AppKit is transitioning modal windows.
        if windowShouldClose(window) { window.close() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        commandContext.setKeyWindow(true)
        ClipEditorCommandRouter.shared.activate(commandContext)
        ExternalMediaOpenCoordinator.shared.activate(controller: commandContext.controller)
    }

    func windowDidEndSheet(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.finishConfirmedClose()
        }
        // Refresh menu ownership after the native sheet has actually detached.
        guard window?.isKeyWindow == true else { return }
        commandContext.setKeyWindow(true)
        ClipEditorCommandRouter.shared.activate(commandContext)
    }

    func windowDidResignKey(_ notification: Notification) {
        commandContext.setKeyWindow(false)
        ClipEditorCommandRouter.shared.deactivate(commandContext)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closeWasConfirmed, commandContext.hasUncommittedChanges else { return true }
        commandContext.requestCloseConfirmation()
        return false
    }

    private func handleCloseDecision(_ decision: ClipEditorCloseDecision) {
        confirmedDecision = decision
        Task { @MainActor [weak self] in self?.finishConfirmedClose() }
    }

    private func finishConfirmedClose() {
        guard let window, window.attachedSheet == nil, let decision = confirmedDecision else { return }
        confirmedDecision = nil
        switch decision {
        case .update:
            guard commandContext.performUpdate() else { finishCancelledClose(); return }
            closeWasConfirmed = true
            window.close()
        case .discard:
            closeWasConfirmed = true
            window.close()
        case .cancel:
            finishCancelledClose()
        }
    }

    private func finishCancelledClose() {
        let completion = pendingCloseCompletion
        pendingCloseCompletion = nil
        completion?(false)
    }

    func windowWillClose(_ notification: Notification) {
        commandContext.commitImageInput = nil
        commandContext.cancelPendingPlacements()
        commandContext.controller.quitEdits.remove(quitDraftID)
        commandContext.setKeyWindow(false)
        ClipEditorCommandRouter.shared.deactivate(commandContext)
        let completion = pendingCloseCompletion
        pendingCloseCompletion = nil
        onClose?()
        onClose = nil
        completion?(true)
    }
}

struct ClipEditorWindowView: View {
	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @ObservedObject var controller: ProjectController
    let asset: MediaAssetRecord
    let editSelection: EditorSelection
    let initialSegments: [SourceSegment]
    @ObservedObject var commandContext: ClipPlacementCommandContext

    var body: some View {
        Group {
            if asset.image != nil {
                ImageCuttingBoard(context: commandContext)
            } else {
                SourceClipEditorView(controller: controller, asset: asset, editSelection: editSelection,
                    initialSegments: initialSegments, commandContext: commandContext)
            }
        }
        .focusedObject(controller)
        .focusedObject(commandContext)
        .onExitCommand {
            guard commandContext.hostWindow?.attachedSheet == nil,
                  NSApp.modalWindow == nil else { return }
            commandContext.hostWindow?.performClose(nil)
        }
        .sheet(isPresented: $commandContext.closeConfirmationRequested,
               onDismiss: commandContext.completeCloseConfirmation) {
            ClipEditorCloseConfirmationView(commandContext: commandContext)
        }
        .applicationMessage(
			commandContext.trackPlacementAction == nil || commandContext.imageDraft != nil
                ? commandContext.presentedError.map {
                    ApplicationMessageDescriptor(title: $0.title, message: $0.message)
                }
                : nil
        ) {
            commandContext.presentedError = nil
        }
		.frame(minWidth: asset.image == nil ? 740 : max(740, 560 * textSize.scale),
			minHeight: minimumContentHeight)
	}

	private var minimumContentHeight: CGFloat? {
		if asset.image != nil { return nil }
		guard commandContext.editsVideo else { return 580 }
		return ClipEditorLayout.minimumVideoContentHeight(textSize: textSize, hasAudio: asset.hasAudio)
    }
}

private struct ClipEditorCloseConfirmationView: View {
    @ObservedObject var commandContext: ClipPlacementCommandContext

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Update Clip Before Closing?")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("This timeline clip has changes that have not been applied to the project.")
            HStack {
                Button("Cancel") { commandContext.chooseCloseDecision(.cancel) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Close without Updating", role: .destructive) {
                    commandContext.chooseCloseDecision(.discard)
                }
                NativeDefaultButton(title: commandContext.imageDraft != nil ? "Update Image" : "Update Clip") {
                    commandContext.chooseCloseDecision(.update)
                }
            }
        }
        .padding(20)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private extension PlacementAction {
    var failureTitle: String {
        switch self {
        case .append: "Clip Could Not Be Appended to Track"
        case .insert: "Clip Could Not Be Inserted on Track"
        case .replaceRemainder: "Clip Could Not Be Added to Track"
        case .cutawaySourceAudio, .cutawayPrimaryAudio: "Clip Could Not Be Added to Timeline"
        }
    }
}
