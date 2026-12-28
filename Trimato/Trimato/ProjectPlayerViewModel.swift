import AVFoundation
import AppKit
import Combine
import Foundation

struct ProjectPreviewFailure: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let transitionID: UUID?
}

nonisolated struct ProjectEditPoint: Equatable, Sendable {
    let time: ProjectTime
    var hasVideo: Bool
    var hasAudio: Bool
    var captionText: String? = nil
    var markerTitle: String? = nil
    var clipName: String? = nil
    var recordingPurpose: RecordingPurpose? = nil

    var spokenName: String {
        if let markerTitle { return markerTitle }
        if let captionText { return "Caption: \(captionText)" }
        if let clipName {
            if recordingPurpose == .audioDescription { return "Audio description: \(clipName)" }
            if recordingPurpose == .voiceOver { return "Voice over: \(clipName)" }
            if hasVideo { return "Video edit point: \(clipName)" }
            if hasAudio { return "Audio edit point: \(clipName)" }
            return clipName
        }
        if hasVideo, hasAudio { return "Video and audio edit point" }
        if hasVideo { return "Video edit point" }
        if hasAudio { return "Audio edit point" }
        return "Edit point"
    }
}

private nonisolated enum ProjectPreviewPreparationError: LocalizedError {
	case timedOut(String)
	case unavailable

    var errorDescription: String? {
        switch self {
		case .timedOut(let operation):
			"Timed out while waiting for \(operation). Retry the preview."
		case .unavailable:
			"Trimato couldn’t prepare playback. Retry the preview."
        }
    }
}

private nonisolated final class ProjectPreviewOperationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func value() async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func succeed() { resolve(.success(())) }
    func fail(_ error: Error) { resolve(.failure(error)) }

    private func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// Source selections and browser organization do not change timeline playback.
/// Keep a value snapshot so Undo/Redo follows the same invalidation rules as edits.
nonisolated struct ProjectPreviewInput: Equatable {
    private let playback: TrimatoProject

    init(_ project: TrimatoProject) {
        var value = project
        value.name = ""
        value.masterVolumeDB = 0
        value.folders = []
        value.targetDuration = nil
        value.tracks.removeAll { $0.kind == .captions || $0.kind == .markers }
        let used = Set((value.tracks.flatMap(\.clips) + value.primaryTimeline).map(\.assetID)
                       + value.cutaways.map(\.assetID))
        value.media = value.media.filter { used.contains($0.id) }.map { asset in
            var asset = asset
            asset.sourceEdit = []
            asset.name = ""
            return asset
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        for track in value.tracks.indices {
            value.tracks[track].name = ""
            value.tracks[track].mix = .neutral
            if value.tracks[track].kind == .audio { value.tracks[track].isMuted = false }
            value.tracks[track].clips = value.tracks[track].clips.map(Self.withoutDisplayName)
        }
        value.primaryTimeline = value.primaryTimeline.map(Self.withoutDisplayName)
        for index in value.cutaways.indices {
            value.cutaways[index].name = ""
            value.cutaways[index].customName = nil
            value.cutaways[index].labelOrdinal = nil
        }
        playback = value
    }

    private static func withoutDisplayName(_ clip: TimelineClip) -> TimelineClip {
        var clip = clip
        clip.name = ""
        clip.customName = nil
        clip.labelOrdinal = nil
        return clip
    }
}

@MainActor
final class ProjectPlayerViewModel: ObservableObject {
    private var mixProcessors: [TrackMixProcessor] = []
    private var hasSpatialAudio = false
    private var spatialPlaybackProject: TrimatoProject?
    private var spatialMediaURLs: [UUID: URL] = [:]
    private var spatialMixRebuildTask: Task<Void, Never>?
	private var resumeAfterSpatialMix = false

	// Keep the native controls in place during an edit, but never send a
	// transport command to the previous revision of the timeline.
	private enum PendingPlayback {
		case play, mixer, shuttle(Int), caption(ProjectTimeRange)
	}
	private var pendingPlayback: PendingPlayback?
	private var pendingPosition: ProjectTime?
	private var positionCompletion: ((Bool) -> Void)?
	private var awaitingPreview: Bool { preparationRequestTask != nil || isPreparing }

	private func queueToggle(_ action: PendingPlayback) {
		if pendingPlayback != nil || resumeAfterSpatialMix {
			pendingPlayback = nil
			resumeAfterSpatialMix = false
		} else {
			pendingPlayback = action
		}
	}

	private func clearPreviewCommands() {
		pendingPlayback = nil
		resumeAfterSpatialMix = false
		pendingPosition = nil
		let completion = positionCompletion
		positionCompletion = nil
		completion?(false)
	}

	private func applyPreviewCommands() {
		guard !awaitingPreview, !spatialMixBlocked else { return }
		let action = pendingPlayback ?? (resumeAfterSpatialMix ? .play : nil)
		pendingPlayback = nil
		resumeAfterSpatialMix = false
		let completion = positionCompletion
		positionCompletion = nil
		completion?(true)
		guard canControlPlayback, !awaitingPreview else { return }
		switch action {
		case .play: togglePlayback()
		case .mixer: toggleMixerPlayback()
		case .shuttle(let index):
			jklIndex = index
			applyJKLRate()
		case .caption(let range): playCaptionRange(range)
		case nil: break
		}
	}

    private func spatialMixMatches(_ project: TrimatoProject) -> Bool {
        guard let previous = spatialPlaybackProject, previous.masterVolumeDB == project.masterVolumeDB else { return false }
        let old = previous.tracks.filter { $0.kind == .audio }
        let new = project.tracks.filter { $0.kind == .audio }
        return old.count == new.count && zip(old, new).allSatisfy { $0.id == $1.id && $0.mix == $1.mix && $0.isMuted == $1.isMuted }
    }
    private var spatialMixBlocked = false
    private var mixBindings: [CMPersistentTrackID: ProjectMixBinding] = [:]
    private var latestMixProject: TrimatoProject?
    private var soloTrackIDs: Set<UUID> = []

    private var appliedDuckingRanges: [ProjectTimeRange] = []
    func updateMix(project: TrimatoProject, solo: Set<UUID>? = nil, refreshEnvelopes: Bool = false) {
        let nextSolo = solo ?? soloTrackIDs
        guard refreshEnvelopes || latestMixProject != project || nextSolo != soloTrackIDs else { return }
        latestMixProject = project
		soloTrackIDs = nextSolo
		// Apply live mix changes to the incoming item at installation, not
		// to a superseded spatial item that could start a competing rebuild.
		if preparationRequestTask != nil { return }
        let validSolo = soloTrackIDs.intersection(Set(project.tracks.filter { $0.kind == .audio }.map(\.id)))
        var listeningProject = project
        if !validSolo.isEmpty {
            for index in listeningProject.tracks.indices where listeningProject.tracks[index].kind == .audio && !validSolo.contains(listeningProject.tracks[index].id) {
                listeningProject.tracks[index].isMuted = true
            }
        }
        if audioNotice != nil, (try? SpatialAudioPlan.validateControls(listeningProject)) != nil,
           !spatialMixMatches(listeningProject) {
            startPreparation(project: listeningProject, mediaURLs: spatialMediaURLs, initialTime: ProjectTime(player.currentTime()))
            return
        }
        if hasSpatialAudio {
            do {
                try SpatialAudioPlan.validateControls(listeningProject)
                if spatialMixBlocked {
                    errorMessage = nil
                    currentPreviewFailure = nil
                    presentedPreviewFailure = nil
                }
                spatialMixBlocked = false
                if !spatialMixMatches(listeningProject) {
                    resumeAfterSpatialMix = resumeAfterSpatialMix || player.rate != 0
                    player.pause()
                    spatialMixBlocked = true
                    isPreparing = true
                    preparationProgress = 0
                    spatialMixRebuildTask?.cancel()
                    spatialMixRebuildTask = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                        guard let self else { return }
                        self.spatialMixRebuildTask = nil
                        self.startPreparation(project: listeningProject, mediaURLs: self.spatialMediaURLs, initialTime: ProjectTime(self.player.currentTime()))
                    }
                    return
                }
                if spatialMixRebuildTask != nil {
                    spatialMixRebuildTask?.cancel()
                    spatialMixRebuildTask = nil
                    isPreparing = false
                    preparationProgress = nil
					applyPreviewCommands()
                }
            } catch {
                // Unsupported spatial effects still have a usable stereo preview;
                // the builder labels it and Export keeps the audio choice explicit.
                resumeAfterSpatialMix = resumeAfterSpatialMix || player.rate != 0
                startPreparation(project: listeningProject, mediaURLs: spatialMediaURLs, initialTime: ProjectTime(player.currentTime()))
                return
            }
        }
        let ranges = listeningProject.descriptionDucking.ranges(in: listeningProject)
        if let item = player.currentItem, let mix = item.audioMix, refreshEnvelopes || appliedDuckingRanges != ranges {
            item.audioMix = ProjectCompositionBuilder.refreshingAudioEnvelopes(project: listeningProject, original: mix, bindings: mixBindings)
        }
        appliedDuckingRanges = ranges
        for processor in mixProcessors {
            guard let track = listeningProject.track(id: processor.trackID) else { continue }
            processor.update(track.mix.matrix(masterDB: project.masterVolumeDB, silent: track.isMuted))
        }
    }

    let player = AVPlayer()
    @Published private(set) var isPreparing = false
    @Published private(set) var isInitialPreparationPending: Bool
    @Published private(set) var preparationProgress: Double?
    @Published private(set) var preparationWasCancelled = false
    @Published private(set) var hasPreparedPlayerItem = false
    @Published private(set) var audioNotice: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var presentedPreviewFailure: ProjectPreviewFailure?
    @Published private(set) var isPlaying = false
    private var pendingInsertionPlayhead: ProjectTime?
    let playbackClock = ProjectPlaybackClock()
    private(set) var currentTime: ProjectTime {
        get { playbackClock.time }
        set { playbackClock.time = newValue }
    }
    private(set) var currentFrame: Int {
        get { playbackClock.frame }
        set { playbackClock.frame = newValue }
    }
    private(set) var displayTimecode: String {
        get { playbackClock.timecode }
        set { playbackClock.timecode = newValue }
    }
    @Published private(set) var accessibilityTimecodeLabel = AppPreferences.spokenTimecode(seconds: 0, frameRate: 30)
    @Published private(set) var playheadAccessibilityValue = AppPreferences.playheadValue(AppPreferences.spokenTimecode(seconds: 0, frameRate: 30))
    @Published private(set) var showingFrames = AppPreferences.timecodeStyle == .frames
    @Published private(set) var playbackRate: Float = 0
    @Published private(set) var inMarker: ProjectTime? { didSet { refreshMixerLoop(); updateCuttingBoardPlaybackBounds() } }
    @Published private(set) var outMarker: ProjectTime? { didSet { refreshMixerLoop(); updateCuttingBoardPlaybackBounds() } }

    @Published private(set) var authoringPlaybackID: UUID?

    func beginAuthoringPlayback(id: UUID) {
        stopCaptionRangePlayback(preservingSettlingPosition: false)
        endMixerPlayback()
        player.pause()
        authoringPlaybackID = id
    }

    func endAuthoringPlayback(id: UUID, at time: ProjectTime) {
        guard authoringPlaybackID == id else { return }
        authoringPlaybackID = nil
        seek(to: time)
    }

    var canControlPlayback: Bool {
        authoringPlaybackID == nil && !spatialMixBlocked && Self.canControlPlayback(hasPreparedItem: hasPreparedPlayerItem, isPreparing: isPreparing)
    }

    nonisolated static func canControlPlayback(hasPreparedItem: Bool, isPreparing: Bool) -> Bool {
        hasPreparedItem
    }
    var duration: ProjectTime { projectDuration }
    private var playbackPreviewRange: ProjectTimeRange?
    private var playbackStart: ProjectTime { playbackPreviewRange?.start ?? .zero }
    private var playbackEnd: ProjectTime { playbackPreviewRange?.end ?? projectDuration }

    func time(atPlaybackFraction fraction: Double) -> ProjectTime {
        playbackStart + ProjectTime(seconds: min(max(fraction, 0), 1) * (playbackEnd - playbackStart).seconds)
    }

    func playbackFraction(at time: ProjectTime) -> Double {
        let duration = playbackEnd - playbackStart
        guard duration.isPositive else { return 0 }
        return min(max((time - playbackStart).seconds / duration.seconds, 0), 1)
    }
    var playbackFraction: Double { playbackFraction(at: currentTime) }
    var playbackFractionStep: Double {
        Self.playbackFractionStep(duration: playbackEnd - playbackStart, frameRate: projectFrameRate)
    }
    var inMarkerDisplay: String { inMarker.map { ProjectTimecodeFormatter.string($0) } ?? "Not set" }
    var outMarkerDisplay: String { outMarker.map { ProjectTimecodeFormatter.string($0) } ?? "Not set" }
    var canExport: Bool {
        if inMarker == nil, outMarker == nil { return projectDuration > .zero }
        return exportRange != nil
    }
    var hasValidExportSelection: Bool {
        if inMarker == nil, outMarker == nil { return true }
        return exportRange != nil
    }
    var exportRange: ProjectTimeRange? {
        Self.validExportRange(inMarker: inMarker, outMarker: outMarker)
    }

    private var buildTask: Task<Void, Never>?
    private var preparationRequestTask: Task<Void, Never>?
    private var preparationID: UUID?
    private var rateObserver: AnyCancellable?
    private var timeObserver: Any?
    private var captionBoundaryObserver: Any?
    private var captionPlaybackTask: Task<Void, Never>?
    private var captionPlaybackID: UUID?
    private var captionPlaybackEnd: ProjectTime?
    private var captionPlaybackSettlingTime: ProjectTime?
    private var resumeProjectPlaybackAfterCaptionSettles = false
    private var temporaryMediaURLs: [URL] = []
    private var projectDuration = ProjectTime.zero
    private var videoEndTime = ProjectTime.zero
    private var projectFrameRate = 30.0
    private var baseEditPoints: [ProjectEditPoint] = [] {
		didSet { rebuildBoardPoints() }
	}
	@Published private(set) var boardCaptions: [CaptionCue] = []
	private(set) var editPoints: [ProjectEditPoint] = []
	func setBoardCaptions(_ cues: [CaptionCue]) {
		boardCaptions = cues
		rebuildBoardPoints()
	}
	private func rebuildBoardPoints() {
		guard !boardCaptions.isEmpty else { editPoints = baseEditPoints; return }
		var points = Dictionary(baseEditPoints.map { ($0.time, $0) }, uniquingKeysWith: { first, _ in first })
		for cue in boardCaptions {
			var point = points[cue.start] ?? ProjectEditPoint(time: cue.start, hasVideo: false, hasAudio: false)
			point.captionText = [point.captionText, cue.text].compactMap { $0 }.joined(separator: ", ")
			points[cue.start] = point
		}
		editPoints = points.values.sorted { $0.time < $1.time }
	}
    private var navigationTrackID: UUID?
    private var timecodePreferenceObservation: AnyCancellable?
    private var timecodePreference = TimecodePresentationPreference()
    private var navigationPoint: (time: ProjectTime, title: String)?
    private var seekRequest: UUID?
    private let announcementHandler: ((String) -> Void)?
	private var suppressesPlayheadValueChanges = false
	private weak var editorPlayhead: NSSlider?
	private var undoPreviewRequest: ProjectPreviewInput?
	private var pendingPlayheadConfirmations: [() -> Void] = []
	var announcesPlayheadValueChanges: Bool { navigationPoint == nil && !suppressesPlayheadValueChanges }
    private var jklIndex = 0
    private let jklSpeeds: [Float] = [1, 2, 4, 8]
    private var arrowHolding = false
    private var scrubTask: Task<Void, Never>?
    let frameAudioPreview = FrameAudioPreview()
    private let frameSeeker = FrameSeekCoordinator()
    private var frameStepPosition: ProjectTime?
    var isPlayheadMoving: Bool { player.rate != 0 || isScrubbing || isSteppingFrames }

    private var isScrubbing = false {
        didSet { playbackClock.updateMotion(isPlayheadMoving) }
    }
    private var isSteppingFrames = false {
        didSet { playbackClock.updateMotion(isPlayheadMoving) }
    }
    private var keyEventMonitor: Any?
    private var markerKeyDown: UInt16?
    private var keyboardCommandsAreActive: (() -> Bool)?
    private weak var cuttingBoardKeyboardWindow: NSWindow?
    private var bladeAtPlayhead: (() -> Void)?
    private var standardTransition: (() -> Void)?
    private var quickCrossTransition: (() -> Void)?
    private var quickFade: (() -> Void)?
    private var openClipAtPlayhead: (() -> Void)?
    private var openGenerator: (() -> Void)?
    private var selectAdjacentTrack: ((Int) -> Void)?
    private var positionActiveClipHead: (() -> Void)?
    private var positionActiveClipTail: (() -> Void)?
    private var trimActiveClipStart: (() -> Void)?
    private var trimActiveClipEnd: (() -> Void)?
    private var playheadChanged: ((ProjectTime) -> Void)?
    private var currentPreviewFailure: ProjectPreviewFailure?

    init(awaitingInitialPreparation: Bool = false, announcementHandler: ((String) -> Void)? = nil) {
        self.announcementHandler = announcementHandler
        isInitialPreparationPending = awaitingInitialPreparation
        preparationProgress = awaitingInitialPreparation ? 0 : nil
        timecodePreferenceObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshTimecodePreference() }
        AudioOutputManager.shared.register(player)
        player.automaticallyWaitsToMinimizeStalling = false
        rateObserver = player.publisher(for: \.rate)
            .receive(on: RunLoop.main)
            .sink { [weak self] rate in
                guard let self else { return }
				if rate != 0, self.player.rate != 0 { self.suppressesPlayheadValueChanges = false }
                self.playbackClock.updateMotion(self.isPlayheadMoving)
                self.isPlaying = rate != 0
                self.playbackRate = rate
                if rate == 0, !self.isScrubbing, !self.isSteppingFrames {
                    if self.pendingInsertionPlayhead == nil, self.hasPreparedPlayerItem,
					   !self.awaitingPreview {
                        self.updateDisplayedTime(self.captionPlaybackSettlingTime ?? ProjectTime(self.player.currentTime()))
                    }
                    self.refreshAccessibilityValueForFocus()
                }
            }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
				guard let self, !self.awaitingPreview, self.pendingInsertionPlayhead == nil else { return }
                if let settlingTime = self.captionPlaybackSettlingTime {
                    self.updateDisplayedTime(settlingTime)
                    return
                }
                self.repeatMixerRangeIfNeeded()
                let projectTime = self.player.rate == 0 && !self.isScrubbing
                    ? (self.frameStepPosition ?? ProjectTime(self.player.currentTime()))
                    : ProjectTime(time)
                if let playbackID = self.captionPlaybackID,
                   let end = self.captionPlaybackEnd,
                   projectTime >= end {
                    self.finishCaptionRangePlayback(at: end, playbackID: playbackID)
                } else {
                    self.updateDisplayedTime(projectTime)
                }
            }
        }
        setupKeyEventMonitor()
    }

    deinit {
        mixerRestartTask?.cancel()
        if let mixerLoopObserver { player.removeTimeObserver(mixerLoopObserver) }
        preparationRequestTask?.cancel()
        buildTask?.cancel()
        scrubTask?.cancel()
        captionPlaybackTask?.cancel()
        for url in temporaryMediaURLs { ProxyMediaManager.removeProxy(at: url) }
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let captionBoundaryObserver { player.removeTimeObserver(captionBoundaryObserver) }
        if let keyEventMonitor { NSEvent.removeMonitor(keyEventMonitor) }
    }

    var cuttingBoardEffectControlFocused = false

    func scopeKeyboardCommands(to isActive: @escaping () -> Bool) {
        keyboardCommandsAreActive = isActive
    }

    func scopeCuttingBoardKeyboardCommands(to window: NSWindow) {
        cuttingBoardKeyboardWindow = window
        scopeKeyboardCommands { [weak window] in
            window?.isKeyWindow == true && window?.attachedSheet == nil &&
                NSApp.modalWindow == nil && QuitReviewState.shared.coordinator == nil
        }
    }

    func onPlayheadChange(_ handler: @escaping (ProjectTime) -> Void) {
        playheadChanged = handler
    }

    func onBladeAtPlayhead(_ handler: @escaping () -> Void) {
        bladeAtPlayhead = handler
    }

    func onStandardTransition(_ handler: @escaping () -> Void) {
        standardTransition = handler
    }

    func onQuickCrossTransition(_ handler: @escaping () -> Void) {
        quickCrossTransition = handler
    }

    func onQuickFade(_ handler: @escaping () -> Void) {
        quickFade = handler
    }

    func onOpenClipAtPlayhead(_ handler: @escaping () -> Void) {
        openClipAtPlayhead = handler
    }

    func onOpenGenerator(_ handler: @escaping () -> Void) {
        openGenerator = handler
    }

    func onSelectAdjacentTrack(_ handler: @escaping (Int) -> Void) {
        selectAdjacentTrack = handler
    }

    func onPositionActiveClipHead(_ handler: @escaping () -> Void) {
        positionActiveClipHead = handler
    }

    func onPositionActiveClipTail(_ handler: @escaping () -> Void) {
        positionActiveClipTail = handler
    }

    func onTrimActiveClipStart(_ handler: @escaping () -> Void) {
        trimActiveClipStart = handler
    }

    func onTrimActiveClipEnd(_ handler: @escaping () -> Void) {
        trimActiveClipEnd = handler
    }

    func trimActiveClipStartToPlayhead() {
        guard canControlPlayback else { return }
        trimActiveClipStart?()
    }

    func trimActiveClipEndToPlayhead() {
        guard canControlPlayback else { return }
        trimActiveClipEnd?()
    }

    func dismissPreviewFailure() {
        presentedPreviewFailure = nil
    }

    func showPreviewFailure() {
        guard let errorMessage else { return }
        presentedPreviewFailure = currentPreviewFailure ?? ProjectPreviewFailure(
            title: "Project Preview Unavailable", message: errorMessage, transitionID: nil)
    }

    private var presentsNextPreparationFailure = false

    func retryPreview(project: TrimatoProject, mediaURLs: [UUID: URL], initialTime: ProjectTime) {
        presentsNextPreparationFailure = true
        requestPreparation(project: project, mediaURLs: mediaURLs, initialTime: initialTime)
    }

    func cancelPreparation() {
		clearPreviewCommands()
		let hadPendingSpatialMix = spatialMixRebuildTask != nil
		let hadPendingRequest = preparationRequestTask != nil
        spatialMixRebuildTask?.cancel()
        spatialMixRebuildTask = nil
        resumeAfterSpatialMix = false
        preparationRequestTask?.cancel()
		preparationRequestTask = nil
		if hadPendingRequest {
			hasPreparedPlayerItem = false
			isPreparing = false
			preparationWasCancelled = true
		}
		guard isPreparing else {
            isInitialPreparationPending = false
            preparationProgress = nil
            return
        }
        buildTask?.cancel()
        if hadPendingSpatialMix, buildTask == nil {
            isPreparing = false
            preparationProgress = nil
            spatialMixBlocked = true
        }
    }

	func connectEditorPlayhead(_ slider: NSSlider) {
		editorPlayhead = slider
	}

	func prepareForUndoConfirmation(project: TrimatoProject, mediaURLs: [UUID: URL], initialTime: ProjectTime,
									 confirmation: @escaping () -> Void) -> Bool {
		guard editorPlayhead?.window != nil else { return false }
		pendingPlayheadConfirmations.append(confirmation)
		undoPreviewRequest = ProjectPreviewInput(project)
		requestPreparation(project: project, mediaURLs: mediaURLs, initialTime: initialTime)
		return true
	}

	func consumeUndoPreviewRequest(for project: TrimatoProject) -> Bool {
		guard let undoPreviewRequest else { return false }
		self.undoPreviewRequest = nil
		return undoPreviewRequest == ProjectPreviewInput(project)
	}

	func finishPlayheadUpdate(revision: Int) {
		guard preparationRequestTask == nil, revision == playbackClock.preparationRevision else { return }
		let confirmations = pendingPlayheadConfirmations
		pendingPlayheadConfirmations.removeAll()
		for confirmation in confirmations { confirmation() }
	}

    func requestPreparation(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        initialTime: ProjectTime = .zero
    ) {
        preparationRequestTask?.cancel()
		latestMixProject = project
		buildTask?.cancel()
		buildTask = nil
		spatialMixRebuildTask?.cancel()
		spatialMixRebuildTask = nil
		preparationID = nil
		player.pause()
		preparationRequestTask = Task { @MainActor [weak self] in
            // SwiftUI tasks begin synchronously. Suspend before publishing any
            // preparation state so this never changes the view during its update.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.preparationRequestTask = nil
            self.startPreparation(
                project: project,
                mediaURLs: mediaURLs,
                initialTime: initialTime
            )
        }
    }

    func prepare(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        initialTime: ProjectTime = .zero,
        previewRange: ProjectTimeRange? = nil
    ) {
        preparationRequestTask?.cancel()
        preparationRequestTask = nil
		latestMixProject = project
		playbackPreviewRange = previewRange
        startPreparation(project: project, mediaURLs: mediaURLs, initialTime: initialTime)
    }

    private func startPreparation(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        initialTime: ProjectTime
    ) {
		// Preview rebuilds, including Undo and Redo, may change both the
		// playhead range and its position. Keep their timecode refresh silent.
		suppressesPlayheadValueChanges = true
        setMixerLoopEnabled(false)
        navigationPoint = nil
        let presentsFailure = presentsNextPreparationFailure
        presentsNextPreparationFailure = false
        spatialMixRebuildTask?.cancel()
        spatialMixRebuildTask = nil
        spatialMediaURLs = mediaURLs
        stopCaptionRangePlayback(preservingSettlingPosition: false)
        buildTask?.cancel()
        cancelFrameStepping()
        let preparationID = UUID()
        self.preparationID = preparationID
        player.pause()
        jklIndex = 0
		if pendingPlayback == nil { arrowHolding = false }
		projectDuration = project.duration
        videoEndTime = Self.videoEnd(in: project)
        projectFrameRate = max(project.format.frameRate ?? 30, 1)
        let boundedInitialTime = min(max(initialTime, .zero), projectDuration)
		updateDisplayedTime(min(pendingPosition ?? boundedInitialTime, projectDuration))
		if !pendingPlayheadConfirmations.isEmpty { playbackClock.preparationRevision += 1 }
        if let inMarker, inMarker > projectDuration { self.inMarker = nil }
        if let outMarker, outMarker > projectDuration { self.outMarker = nil }
        baseEditPoints = Self.editPoints(in: project, trackID: navigationTrackID)
        guard project.tracks.contains(where: { !$0.clips.isEmpty }) else {
			clearPreviewCommands()
			player.replaceCurrentItem(with: nil)
			removeTemporaryMedia()
            hasSpatialAudio = false
            audioNotice = nil
            spatialPlaybackProject = nil
            spatialMixBlocked = false
            hasPreparedPlayerItem = false
            isPreparing = false
            isInitialPreparationPending = false
            preparationProgress = nil
            errorMessage = nil
            currentPreviewFailure = nil
            presentedPreviewFailure = nil
            return
        }
        isPreparing = true
        preparationProgress = 0
        preparationWasCancelled = false
        errorMessage = nil
        currentPreviewFailure = nil
        presentedPreviewFailure = nil
        buildTask = Task { @MainActor in
            defer { if self.preparationID == preparationID { self.buildTask = nil } }
            var pendingTemporaryMediaURLs: [URL] = []
            do {
                let result = try await ProjectCompositionBuilder.build(
                    project: project,
                    mediaURLs: mediaURLs,
                    purpose: .preview,
                    progress: { [weak self] progress in
                        guard let self, self.preparationID == preparationID else { return }
                        self.preparationProgress = min(max(progress, 0), 0.9)
                    }
                )
                pendingTemporaryMediaURLs = result.temporaryMediaURLs
                try Task.checkCancellation()
                guard self.preparationID == preparationID else {
                    Self.removeTemporaryMedia(at: pendingTemporaryMediaURLs)
                    return
                }
				let item = Self.makeTransitionPreviewItem(from: result)
                audioNotice = result.audioNotice
                hasSpatialAudio = result.spatialAudio != nil
                spatialPlaybackProject = project
                spatialMixBlocked = false
                mixProcessors = result.mixProcessors
                mixBindings = result.mixBindings
				// Keep the previous item's files available until the replacement has
				// been installed and AVFoundation has completed its initial seek.
				let previousTemporaryMediaURLs = temporaryMediaURLs
                player.replaceCurrentItem(with: item)
				temporaryMediaURLs = pendingTemporaryMediaURLs
				pendingTemporaryMediaURLs.removeAll()
				defer { Self.removeTemporaryMedia(at: previousTemporaryMediaURLs) }
                updateCuttingBoardPlaybackBounds()
                updateMix(project: latestMixProject ?? project, refreshEnvelopes: true)
				let position = try await positionPreview(item, at: boundedInitialTime,
					duration: projectDuration, revision: preparationID)
				guard self.preparationID == preparationID, !Task.isCancelled else { return }
				hasPreparedPlayerItem = true
				pendingInsertionPlayhead = nil
				updateDisplayedTime(position)
                preparationProgress = 1
                isPreparing = spatialMixRebuildTask != nil
                isInitialPreparationPending = false
                if !spatialMixBlocked {
                    currentPreviewFailure = nil
                    presentedPreviewFailure = nil
                }
				applyPreviewCommands()
            } catch is CancellationError {
                Self.removeTemporaryMedia(at: pendingTemporaryMediaURLs)
                if self.preparationID == preparationID {
					clearPreviewCommands()
					hasPreparedPlayerItem = false
					preparationWasCancelled = true
                    isPreparing = false
                    isInitialPreparationPending = false
                    preparationProgress = nil
                }
            } catch {
                Self.removeTemporaryMedia(at: pendingTemporaryMediaURLs)
                if self.preparationID == preparationID {
					clearPreviewCommands()
					hasPreparedPlayerItem = false
                    // A cancelled worker may throw its own error instead of
                    // CancellationError. Respect cancellation before reporting it.
                    if Task.isCancelled {
                        preparationWasCancelled = true
                        isPreparing = false
                        isInitialPreparationPending = false
                        preparationProgress = nil
                        return
                    }
                    player.replaceCurrentItem(with: nil)
					removeTemporaryMedia()
                    isPreparing = false
                    isInitialPreparationPending = false
                    preparationProgress = nil
                    let failure: ProjectPreviewFailure
                    if let transitionError = error as? ProjectTransitionRenderError {
                        failure = ProjectPreviewFailure(
                            title: "Project Preview Could Not Be Updated",
                            message: transitionError.localizedDescription,
                            transitionID: transitionError.transitionID
                        )
                    } else {
                        failure = ProjectPreviewFailure(
                            title: "Project Preview Could Not Be Updated",
                            message: Self.previewFailureMessage(for: error),
                            transitionID: nil
                        )
                    }
                    errorMessage = failure.message
                    currentPreviewFailure = failure
                    if presentsFailure { presentedPreviewFailure = failure }
                    // Keep background failures available through Show Preview
                    // Error. Only that explicit action may present the alert.
                }
            }
        }
    }

    nonisolated static func previewFailureMessage(for error: Error) -> String {
		if error is ProjectPreviewPreparationError { return error.localizedDescription }
		if error is ProjectCompositionError {
            return error.localizedDescription
        }
        return "Trimato could not rebuild project playback. \(ProjectCompositionError.failureDetail(for: error))"
    }

    func prepareTransitionPreview(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        initialTime: ProjectTime,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
		preparationRequestTask?.cancel()
		preparationRequestTask = nil
		cancelMixerRestart()
		stopCaptionRangePlayback(preservingSettlingPosition: false)
		buildTask?.cancel()
		cancelFrameStepping()
		let requestID = UUID()
        preparationID = requestID
        player.pause()
        isPreparing = true
        errorMessage = nil
        currentPreviewFailure = nil
        presentedPreviewFailure = nil

        var pendingTemporaryMediaURLs: [URL] = []
        let previousPlayerItem = player.currentItem
        let previouslyHadPreparedPlayerItem = hasPreparedPlayerItem
        let previousMixProcessors = mixProcessors
        let previousMixBindings = mixBindings
        let previousMixProject = latestMixProject
        let previousSpatialProject = spatialPlaybackProject
        let previousSpatialURLs = spatialMediaURLs
        let previousSpatialAudio = hasSpatialAudio
        let previousSpatialMixBlocked = spatialMixBlocked
        var replacedPlayerItem = false
        var stagingPlayer: AVPlayer?
        do {
            let result = try await ProjectCompositionBuilder.build(
                project: project,
                mediaURLs: mediaURLs,
                purpose: .preview,
                progress: progress
            )
            pendingTemporaryMediaURLs = result.temporaryMediaURLs
            try Task.checkCancellation()
            guard preparationID == requestID else { throw CancellationError() }

            let stagedItem = Self.makeTransitionPreviewItem(from: result)
            if let originalMix = result.audioMix {
                let stagingMix = AVMutableAudioMix()
                stagingMix.inputParameters = try originalMix.inputParameters.enumerated().map { index, original in
                    let parameters = original.mutableCopy() as! AVMutableAudioMixInputParameters
                    parameters.audioTapProcessor = try result.mixProcessors[index].copyProcessor().makeTap()
                    return parameters
                }
                stagedItem.audioMix = stagingMix
            }
            let duration = project.duration
            let boundedInitialTime = min(max(initialTime, .zero), duration)
            let stagedPlayer = AVPlayer(playerItem: stagedItem)
            AudioOutputManager.shared.register(stagedPlayer)
            stagingPlayer = stagedPlayer
            stagedPlayer.automaticallyWaitsToMinimizeStalling = false
            try await waitUntilReadyToPlay(stagedItem)
			try await seekForPreview(
                player: stagedPlayer,
                to: boundedInitialTime.cmTime,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard stagedItem.status == .readyToPlay else {
                throw stagedItem.error ?? ProjectTimelineError.transitionNotAvailable(
                    "The transition preview could not be prepared for playback."
                )
            }
            try Task.checkCancellation()
            guard preparationID == requestID else { throw CancellationError() }
            stagedPlayer.replaceCurrentItem(with: nil)
            stagingPlayer = nil

            let committedItem = Self.makeTransitionPreviewItem(from: result)
            player.replaceCurrentItem(with: committedItem)
            hasSpatialAudio = result.spatialAudio != nil
            spatialPlaybackProject = project
            spatialMediaURLs = mediaURLs
            spatialMixBlocked = false
            mixProcessors = result.mixProcessors
            mixBindings = result.mixBindings
            // This item was built from the candidate containing the new fades.
            // Reapplying the previous project's envelopes here removes those fades.
            updateMix(project: project, refreshEnvelopes: true)
            replacedPlayerItem = true
			progress(0.95)
			let position = try await positionPreview(committedItem, at: boundedInitialTime,
				duration: duration, revision: requestID)
            try Task.checkCancellation()
            guard preparationID == requestID else { throw CancellationError() }

            removeTemporaryMedia()
            temporaryMediaURLs = pendingTemporaryMediaURLs
            pendingTemporaryMediaURLs.removeAll()
            projectDuration = duration
            videoEndTime = Self.videoEnd(in: project)
            projectFrameRate = max(project.format.frameRate ?? 30, 1)
            baseEditPoints = Self.editPoints(in: project, trackID: navigationTrackID)
			updateDisplayedTime(position)
			hasPreparedPlayerItem = true
			isPreparing = false
			applyPreviewCommands()
			progress(1)
        } catch {
            stagingPlayer?.replaceCurrentItem(with: nil)
			if replacedPlayerItem, preparationID == requestID {
                player.replaceCurrentItem(with: previousPlayerItem)
                mixProcessors = previousMixProcessors
                mixBindings = previousMixBindings
                latestMixProject = previousMixProject
                spatialPlaybackProject = previousSpatialProject
                spatialMediaURLs = previousSpatialURLs
                hasSpatialAudio = previousSpatialAudio
                spatialMixBlocked = previousSpatialMixBlocked
                hasPreparedPlayerItem = previouslyHadPreparedPlayerItem
            }
            Self.removeTemporaryMedia(at: pendingTemporaryMediaURLs)
			if preparationID == requestID {
				clearPreviewCommands()
				isPreparing = false
			}
            throw error
        }
    }

    static func makeTransitionPreviewItem(
        from result: ProjectCompositionResult
    ) -> AVPlayerItem {
        let item = AVPlayerItem(asset: result.playbackAsset)
        item.videoComposition = result.playbackVideoComposition
        item.appliesPerFrameHDRDisplayMetadata = false
        item.audioMix = result.audioMix
        return item
    }

	private func positionPreview(_ item: AVPlayerItem, at initial: ProjectTime,
		duration: ProjectTime, revision: UUID) async throws -> ProjectTime {
		try Task.checkCancellation()
		try await waitUntilReadyToPlay(item)
		var target = initial
		repeat {
			try Task.checkCancellation()
			guard preparationID == revision, player.currentItem === item else { throw CancellationError() }
			target = min(max(pendingPosition ?? target, .zero), duration)
			try await seekForPreview(player: player, to: target.cmTime,
				toleranceBefore: .zero, toleranceAfter: .zero)
			try Task.checkCancellation()
			guard preparationID == revision else { throw CancellationError() }
		} while pendingPosition.map({ min(max($0, .zero), duration) != target }) == true
		pendingPosition = nil
		guard item.status == .readyToPlay, player.currentItem === item else {
			throw item.error ?? ProjectPreviewPreparationError.unavailable
		}
		return target
	}

    private func waitUntilReadyToPlay(_ item: AVPlayerItem) async throws {
        if item.status == .readyToPlay { return }
        if item.status == .failed {
			throw item.error ?? ProjectPreviewPreparationError.unavailable
        }
        let waiter = ProjectPreviewOperationWaiter()
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            switch item.status {
            case .readyToPlay:
                waiter.succeed()
            case .failed:
				waiter.fail(item.error ?? ProjectPreviewPreparationError.unavailable)
            case .unknown:
                break
            @unknown default:
                break
            }
        }
        defer { observation.invalidate() }
		try await waitForPreviewOperation(waiter, operation: "the project preview")
    }

	private func seekForPreview(
        player: AVPlayer,
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime
    ) async throws {
		guard let item = player.currentItem else { throw ProjectPreviewPreparationError.unavailable }
        let waiter = ProjectPreviewOperationWaiter()
        player.seek(
            to: time,
            toleranceBefore: toleranceBefore,
            toleranceAfter: toleranceAfter
        ) { finished in
            if finished {
                waiter.succeed()
            } else {
				waiter.fail(ProjectPreviewPreparationError.unavailable)
            }
        }
        do {
			try await waitForPreviewOperation(waiter, operation: "positioning the project playhead")
        } catch {
            item.cancelPendingSeeks()
            throw error
        }
    }

	private func waitForPreviewOperation(
        _ waiter: ProjectPreviewOperationWaiter,
        operation: String
    ) async throws {
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            waiter.fail(ProjectPreviewPreparationError.timedOut(operation))
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await waiter.value()
        } onCancel: {
            waiter.fail(CancellationError())
        }
    }

    @Published private(set) var playsCuttingBoardRange = false

    func remapAfterSilenceTrim(_ map: SilenceTimeMap) {
        inMarker = inMarker.map(map.remap)
        outMarker = outMarker.map(map.remap)
        updateDisplayedTime(map.remap(precisePlayhead))
    }

    func setPlaysCuttingBoardRange(_ enabled: Bool) {
        playsCuttingBoardRange = enabled && exportRange != nil
        updateCuttingBoardPlaybackBounds()
    }

    private func updateCuttingBoardPlaybackBounds() {
        if playsCuttingBoardRange && exportRange == nil { playsCuttingBoardRange = false }
        let range = playbackPreviewRange ?? (playsCuttingBoardRange ? exportRange : nil)
        player.currentItem?.forwardPlaybackEndTime = range?.end.cmTime ?? .invalid
        player.currentItem?.reversePlaybackEndTime = range?.start.cmTime ?? .invalid
    }

    @Published private(set) var mixerLoopEnabled = false
    private var mixerLoopObserver: Any?
    private var mixerRestartTask: Task<Void, Never>?

    var mixerLoopRange: ProjectTimeRange? {
        guard let range = exportRange, range.start >= .zero, range.end <= projectDuration else { return nil }
        return range
    }

    func setMixerLoopEnabled(_ enabled: Bool) {
        mixerLoopEnabled = enabled && mixerLoopRange != nil
        refreshMixerLoop()
    }

    private func refreshMixerLoop() {
        cancelMixerRestart()
        if let observer = mixerLoopObserver { player.removeTimeObserver(observer) }
        mixerLoopObserver = nil
        guard mixerLoopEnabled else { return }
        guard let range = mixerLoopRange else { mixerLoopEnabled = false; return }
        mixerLoopObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: range.end.cmTime)], queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.repeatMixerRangeIfNeeded() }
        }
        repeatMixerRangeIfNeeded()
    }

    private func repeatMixerRangeIfNeeded() {
        guard mixerLoopEnabled, let range = mixerLoopRange, jklIndex > 0,
              mixerRestartTask == nil, canControlPlayback,
              ProjectTime(player.currentTime()) >= range.end else { return }
        restartMixerPlayback(at: range.start, rate: max(player.rate, 1))
    }

    private func cancelMixerRestart() {
        mixerRestartTask?.cancel()
        mixerRestartTask = nil
    }

    private func restartMixerPlayback(at time: ProjectTime, rate: Float = 1) {
        cancelMixerRestart()
        let item = player.currentItem
        // Seeking preserves a running player rate, avoiding a false pause at each loop.
        mixerRestartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let finished = await player.seek(to: time.cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            mixerRestartTask = nil
			guard finished, player.currentItem === item, canControlPlayback, !awaitingPreview else { return }
            updateDisplayedTime(time)
            jklIndex = max(jklIndex, 1)
            player.rate = rate
        }
    }

    func endMixerPlayback() {
        setMixerLoopEnabled(false)
        stopMixerPlayback()
    }

    func toggleMixerPlayback() {
        guard canControlPlayback else { return }
		if awaitingPreview { queueToggle(.mixer); return }
        if mixerRestartTask != nil {
            stopMixerPlayback()
            return
        }
        if player.rate != 0 { stopMixerPlayback(); return }
        if mixerLoopEnabled, let range = mixerLoopRange {
            let time = ProjectTime(player.currentTime())
            if time < range.start || time >= range.end {
                restartMixerPlayback(at: range.start)
                return
            }
        }
        guard max(currentTime.seconds, player.currentTime().seconds) >= projectDuration.seconds,
              projectDuration > .zero else { togglePlayback(); return }
        cancelFrameStepping()
        stopCaptionRangePlayback(preservingSettlingPosition: false)
        restartMixerPlayback(at: .zero)
    }

    func stopMixerPlayback() {
        mixerRestartTask?.cancel(); mixerRestartTask = nil
        resumeAfterSpatialMix = false
        stop()
    }

    func togglePlayback() {
        guard canControlPlayback else { return }
		if awaitingPreview { queueToggle(.play); return }
        if !isPlaying, let range = playbackPreviewRange ?? (playsCuttingBoardRange ? exportRange : nil) {
            let position = player.currentTime().seconds
            if position < range.start.seconds || VideoPlayerViewModel.shouldRestartPlayback(position: position, end: range.end.seconds) {
                restartMixerPlayback(at: range.start)
                return
            }
        }
        cancelFrameStepping()
        if captionPlaybackSettlingTime != nil {
            resumeProjectPlaybackAfterCaptionSettles = true
            jklIndex = 1
            return
        }
        if hasCaptionPlaybackActivity {
            stopCaptionRangePlayback()
            jklIndex = 1
            player.rate = 1
            return
        }
		if player.rate != 0 {
            stop()
        } else {
            jklIndex = 1
            player.rate = 1
        }
    }

    func playCaptionRange(_ range: ProjectTimeRange) {
		guard canControlPlayback, range.isValid else { return }
		if awaitingPreview { pendingPlayback = .caption(range); return }
        setMixerLoopEnabled(false)
        stopCaptionRangePlayback(preservingSettlingPosition: false)
        let playbackID = UUID()
        captionPlaybackID = playbackID
        captionPlaybackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let finished = await self.player.seek(
                to: range.start.cmTime,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard finished, !Task.isCancelled, self.captionPlaybackID == playbackID else { return }
            self.updateDisplayedTime(range.start)
            self.captionPlaybackEnd = range.end
            self.captionBoundaryObserver = self.player.addBoundaryTimeObserver(
                forTimes: [NSValue(time: range.end.cmTime)],
                queue: .main
            ) { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishCaptionRangePlayback(at: range.end, playbackID: playbackID)
                }
            }
            self.captionPlaybackTask = nil
            self.player.play()
        }
    }

    func stopCaptionRangePlayback(preservingSettlingPosition: Bool = true) {
		if preservingSettlingPosition, case .caption = pendingPlayback { pendingPlayback = nil }
        if preservingSettlingPosition, captionPlaybackSettlingTime != nil {
            player.pause()
            captionPlaybackEnd = nil
            if let captionBoundaryObserver {
                player.removeTimeObserver(captionBoundaryObserver)
                self.captionBoundaryObserver = nil
            }
            return
        }
        captionPlaybackID = nil
        captionPlaybackTask?.cancel()
        captionPlaybackTask = nil
		if !awaitingPreview { player.currentItem?.cancelPendingSeeks() }
		captionPlaybackEnd = nil
        captionPlaybackSettlingTime = nil
        resumeProjectPlaybackAfterCaptionSettles = false
        player.pause()
        if let captionBoundaryObserver {
            player.removeTimeObserver(captionBoundaryObserver)
            self.captionBoundaryObserver = nil
        }
    }

    private var hasCaptionPlaybackActivity: Bool {
        captionPlaybackID != nil || captionPlaybackEnd != nil ||
            captionPlaybackSettlingTime != nil || captionPlaybackTask != nil
    }

    private func finishCaptionRangePlayback(at end: ProjectTime, playbackID: UUID) {
        guard captionPlaybackID == playbackID else { return }
        let finalTime = min(end, playbackEnd)
        captionPlaybackTask?.cancel()
        captionPlaybackTask = nil
        captionPlaybackEnd = nil
        captionPlaybackSettlingTime = finalTime
        resumeProjectPlaybackAfterCaptionSettles = false
        player.pause()
        if let captionBoundaryObserver {
            player.removeTimeObserver(captionBoundaryObserver)
            self.captionBoundaryObserver = nil
        }
        updateDisplayedTime(finalTime)
        captionPlaybackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let finished = await self.player.seek(
                to: finalTime.cmTime,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard finished, !Task.isCancelled,
                  self.captionPlaybackID == playbackID,
                  self.captionPlaybackSettlingTime == finalTime else { return }
            self.updateDisplayedTime(finalTime)
            self.captionPlaybackSettlingTime = nil
            self.captionPlaybackTask = nil
            self.captionPlaybackID = nil
            if self.resumeProjectPlaybackAfterCaptionSettles {
                self.resumeProjectPlaybackAfterCaptionSettles = false
                self.jklIndex = 1
                self.player.rate = 1
            }
        }
    }

    func setPreviewEditPoints(_ points: [ProjectEditPoint]) {
        baseEditPoints = points.sorted { $0.time < $1.time }
    }

    func selectEditPointTrack(_ trackID: UUID?, in project: TrimatoProject) {
        navigationTrackID = trackID
        baseEditPoints = Self.editPoints(in: project, trackID: trackID)
    }

    func stageInsertionPlayhead(_ time: ProjectTime, duration: ProjectTime) {
		suppressesPlayheadValueChanges = true
        pendingInsertionPlayhead = time
        player.pause()
        cancelFrameStepping()
        projectDuration = duration
        updateDisplayedTime(time)
    }

    func seek(to time: ProjectTime) {
        pendingInsertionPlayhead = nil
        cancelFrameStepping()
        seekPrecisely(to: time)
    }

    func seek(toFraction fraction: Double) {
        guard projectDuration > .zero else { return }
        cancelFrameStepping()
        seekPrecisely(to: time(atPlaybackFraction: fraction))
    }

    // Mixer retains its existing display action; Editor opens Jump to Time.
    func toggleTimecodeDisplay() {
        UserDefaults.standard.set((showingFrames ? TimecodeStyle.numeric : .frames).rawValue, forKey: AppPreferenceKey.timecodeStyle)
        refreshTimecodePreference()
        refreshAccessibilityTimecode()
    }

    func prepareJumpToTime() -> JumpToTimeInput {
        cancelFrameStepping()
        stop()
		if !awaitingPreview { player.currentItem?.cancelPendingSeeks() }
		return JumpToTimeInput(position: max(0, precisePlayhead.seconds), duration: projectDuration.seconds,
            frameRate: projectFrameRate, frames: AppPreferences.timecodeStyle == .frames,
            milliseconds: AppPreferences.showMilliseconds())
    }

    func jump(to seconds: Double, completion: @escaping (Bool) -> Void) {
        guard canControlPlayback, seconds.isFinite, seconds >= 0, seconds <= projectDuration.seconds else {
            completion(false); return
        }
        pendingInsertionPlayhead = nil
        cancelFrameStepping()
        stop()
        seekPrecisely(to: ProjectTime(seconds: seconds), completion: completion)
    }

    func markIn() {
        guard canControlPlayback else { return }
        inMarker = currentTime
        announce("In marked at \(spokenTimecode(at: currentTime))")
    }

    func markOut() {
        guard canControlPlayback else { return }
        outMarker = currentTime
        announce("Out marked at \(spokenTimecode(at: currentTime))")
    }

    func clearIn() {
        guard inMarker != nil else { return }
        inMarker = nil
        announce("In marker cleared")
    }

    func clearOut() {
        guard outMarker != nil else { return }
        outMarker = nil
        announce("Out marker cleared")
    }

    func clearCaptionMarkers() {
        inMarker = nil
        outMarker = nil
    }

    func seekBackward() {
        cancelFrameStepping()
        seekPrecisely(to: max(currentTime - ProjectTime(seconds: 10), .zero))
    }

    func seekForward() {
        cancelFrameStepping()
        seekPrecisely(to: min(currentTime + ProjectTime(seconds: 10), projectDuration))
    }

	private func queueShuttle(forward: Bool) {
		var index = 0
		if case .shuttle(let current) = pendingPlayback { index = current }
		pendingPlayback = .shuttle(forward ? min(max(0, index) + 1, jklSpeeds.count)
			: max(min(0, index) - 1, -jklSpeeds.count))
	}

    func pressJ() {
        guard canControlPlayback else { return }
		if awaitingPreview { queueShuttle(forward: false); return }
        if hasCaptionPlaybackActivity {
            stopCaptionRangePlayback(preservingSettlingPosition: false)
        }
        cancelFrameStepping()
        jklIndex = jklIndex > 0 ? -1 : max(jklIndex - 1, -jklSpeeds.count)
        applyJKLRate()
    }

    func pressK() {
        togglePlayback()
    }

    func pressL() {
        guard canControlPlayback else { return }
		if awaitingPreview { queueShuttle(forward: true); return }
        if hasCaptionPlaybackActivity {
            stopCaptionRangePlayback(preservingSettlingPosition: false)
        }
        cancelFrameStepping()
        jklIndex = jklIndex < 0 ? 1 : min(jklIndex + 1, jklSpeeds.count)
        applyJKLRate()
    }

    func stepBackward() { stepBackward(frames: 1) }

    func stepBackward(frames: Int) {
        stepFrame(forward: false, frames: frames)
    }

    func stepForward() { stepForward(frames: 1) }

    func stepForward(frames: Int) {
        stepFrame(forward: true, frames: frames)
    }

    func arrowHeld(forward: Bool) {
        guard canControlPlayback else { return }
        cancelFrameStepping()
		if awaitingPreview {
			arrowHolding = true
			pendingPlayback = .shuttle(forward ? 1 : -1)
			return
		}
		if !arrowHolding {
            arrowHolding = true
            jklIndex = forward ? 1 : -1
        }
        player.rate = forward ? 1 : -1
    }

    func arrowKeyUp() {
        guard arrowHolding else { return }
        arrowHolding = false
        stop()
    }

    func goToPreviousEdit() {
        navigate(to: timelinePoints.last(where: { $0 < currentTime }) ?? .zero)
    }

    func goToNextEdit() {
        navigate(to: timelinePoints.first(where: { $0 > currentTime }) ?? projectDuration)
    }

    func goToStart() {
        navigate(to: playbackStart)
    }

    func goToEnd() {
        navigate(to: playbackEnd)
    }

    func goToVideoEnd() {
        navigate(to: videoEndTime)
    }

    private func removeTemporaryMedia() {
        Self.removeTemporaryMedia(at: temporaryMediaURLs)
        temporaryMediaURLs.removeAll()
    }

    private nonisolated static func removeTemporaryMedia(at urls: [URL]) {
        for url in urls { ProxyMediaManager.removeProxy(at: url) }
    }

    private func stop() {
        cancelMixerRestart()
        jklIndex = 0
        player.pause()
		pendingPlayback = nil
		resumeAfterSpatialMix = false
		if !awaitingPreview, !isScrubbing, !isSteppingFrames, hasPreparedPlayerItem {
            updateDisplayedTime(captionPlaybackSettlingTime ?? ProjectTime(player.currentTime()))
            refreshAccessibilityTimecode()
        }
    }

    private func applyJKLRate() {
        cancelMixerRestart()
        guard jklIndex != 0 else {
            player.pause()
            return
        }
        let speed = jklSpeeds[min(abs(jklIndex) - 1, jklSpeeds.count - 1)]
        player.rate = jklIndex > 0 ? speed : -speed
    }

    private var timelinePoints: [ProjectTime] {
        var points = Set(editPoints.map(\.time))
        if let inMarker { points.insert(inMarker) }
        if let outMarker { points.insert(outMarker) }
        return points.sorted()
    }

    private func stepFrame(forward: Bool, frames: Int = 1) {
		guard canControlPlayback, !arrowHolding else { return }
		pendingPlayback = nil
		resumeAfterSpatialMix = false
		suppressesPlayheadValueChanges = false
        seekRequest = nil
        navigationPoint = nil
        cancelScrub(preservingFrameStepPosition: true)
        isSteppingFrames = true
        jklIndex = 0
        player.pause()
        let frameDestination = Self.frameStepDestination(
            current: frameStepPosition ?? currentTime,
            duration: projectDuration,
            frameRate: projectFrameRate,
            forward: forward, frames: frames
        )
        let destination = min(max(frameDestination, playbackStart), playbackEnd)
        frameStepPosition = destination
        updateDisplayedTime(destination)
		if awaitingPreview {
			isSteppingFrames = false
			seekPrecisely(to: destination)
			return
		}
		frameSeeker.seek(player, to: destination.cmTime) { [weak self] in
            self?.scheduleScrubAudio(returningTo: destination)
        }
    }

    private func seekPrecisely(to time: ProjectTime, navigationValue: String? = nil, announcement: String? = nil, completion: ((Bool) -> Void)? = nil) {
		suppressesPlayheadValueChanges = false
        cancelMixerRestart()
        let bounded = min(max(time, playbackStart), playbackEnd)
		if awaitingPreview {
			pendingPosition = bounded
			let previous = positionCompletion
			positionCompletion = completion
			previous?(false)
			updateDisplayedTime(bounded)
			if let announcement { announce(announcement) }
			return
		}
		let request = UUID()
		seekRequest = request
        let item = player.currentItem
        navigationPoint = navigationValue.map { (bounded, $0) }
        player.seek(to: bounded.cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekRequest == request, self.player.currentItem === item else { completion?(false); return }
                self.seekRequest = nil
                guard finished else {
                    self.navigationPoint = nil
                    self.refreshAccessibilityTimecode()
                    completion?(false)
                    return
                }
                guard !self.isScrubbing, !self.isSteppingFrames else { completion?(false); return }
                self.updateDisplayedTime(ProjectTime(self.player.currentTime()))
                self.refreshAccessibilityTimecode()
                if let announcement { self.announce(announcement) }
                completion?(true)
            }
        }
        updateDisplayedTime(bounded)
    }

    private func navigate(to destination: ProjectTime) {
        cancelFrameStepping()
        let editPoint = editPoints.first { $0.time == destination }
        var announcement = Self.navigationAnnouncement(
            destination: destination,
            duration: projectDuration,
            inMarker: inMarker,
            outMarker: outMarker,
            frameRate: projectFrameRate,
            editPoint: editPoint,
            includeTimecode: AppPreferences.timecodeFeedback == .whenStopped
        )
        if !boardCaptions.isEmpty, let text = editPoint?.captionText,
			destination == .zero || destination == inMarker || destination == outMarker || editPoint?.markerTitle != nil {
			announcement += ", Caption: \(text)"
		}
		seekPrecisely(to: destination, navigationValue: editPoint?.markerTitle ?? announcement,
                      announcement: announcement)
    }

    private func updateDisplayedTime(_ requestedTime: ProjectTime) {
        let time = playbackPreviewRange == nil ? requestedTime : min(max(requestedTime, playbackStart), playbackEnd)
        let changed = currentTime != time
        playbackClock.update(time, frameRate: projectFrameRate)
        if changed { playheadChanged?(time) }
        if player.rate == 0, !isScrubbing, !isSteppingFrames {
            refreshAccessibilityTimecode()
        }
    }

    private func scheduleScrubAudio(returningTo target: ProjectTime) {
        guard frameStepPosition == target, let item = player.currentItem else { return }
        if hasSpatialAudio { schedulePlayerScrubAudio(returningTo: target); return }
        isScrubbing = true
        scrubTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Reader taps have independent render state; never share the player's tap.
                let mix: AVAudioMix?
                if let original = item.audioMix {
                    let copy = AVMutableAudioMix()
                    copy.inputParameters = try original.inputParameters.enumerated().map { index, input in
                        let parameters = input.mutableCopy() as! AVMutableAudioMixInputParameters
                        if input.audioTapProcessor != nil {
                            guard self.mixProcessors.indices.contains(index) else { throw CocoaError(.featureUnsupported) }
                            parameters.audioTapProcessor = try self.mixProcessors[index].copyProcessor().makeTap()
                        }
                        return parameters
                    }
                    mix = copy
                } else { mix = nil }
                var samples = try await FrameAudioSamples.read(asset: item.asset, mix: mix, at: target.cmTime)
                if let range = self.playbackPreviewRange {
                    let seconds = min(0.2, max(0, (range.end - target).seconds))
                    let sampleCount = Int(seconds * FrameAudioSamples.sampleRate) * FrameAudioSamples.channels
                    if samples.count > sampleCount { samples.removeSubrange(sampleCount...) }
                }
                try Task.checkCancellation()
                guard self.frameStepPosition == target, self.player.currentItem === item else { return }
                try self.frameAudioPreview.play(samples, volume: self.player.volume, muted: self.player.isMuted)
                self.isScrubbing = false
                self.finishFrameStepping()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.frameStepPosition == target, self.player.currentItem === item else { return }
                // Preserve audible jogging if a source cannot be read as mixed PCM.
                self.schedulePlayerScrubAudio(returningTo: target)
            }
        }
    }

    private func schedulePlayerScrubAudio(returningTo target: ProjectTime) {
        guard frameStepPosition == target else { return }
        isScrubbing = true
        player.play()
        scrubTask = Task { [weak self] in
            guard let self else { return }
            // Buffering time is not audible preview time. Wait for media progress,
            // with a bounded escape if the player cannot advance.
            let end = min(target + ProjectTime(seconds: 0.2), self.playbackEnd)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ProjectTime(self.player.currentTime()) < end, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard !Task.isCancelled, self.isScrubbing,
                      self.frameStepPosition == target else { return }
            }
            guard !Task.isCancelled, self.isScrubbing,
                  self.frameStepPosition == target else { return }
            self.isScrubbing = false
            self.player.pause()
            await self.player.seek(
                to: target.cmTime,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard !Task.isCancelled, self.frameStepPosition == target else { return }
            self.finishFrameStepping()
        }
    }

    private func finishFrameStepping() {
        isSteppingFrames = false
        if let target = frameStepPosition { updateDisplayedTime(target) }
        refreshAccessibilityTimecode()
    }

    private func cancelScrub(preservingFrameStepPosition: Bool = false) {
        frameAudioPreview.stop()
        frameSeeker.cancel()
        scrubTask?.cancel()
        scrubTask = nil
        if isScrubbing {
            isScrubbing = false
            player.pause()
        }
        if !preservingFrameStepPosition {
            frameStepPosition = nil
        }
    }

    private func cancelFrameStepping() {
        seekRequest = nil
        isSteppingFrames = false
        cancelScrub()
    }

    func refreshTimecodePreference() {
        let next = TimecodePresentationPreference()
        guard next != timecodePreference else { return }
        timecodePreference = next
        showingFrames = next.style == .frames
        if let point = navigationPoint {
            let editPoint = editPoints.first { $0.time == point.time }
            navigationPoint = (point.time, editPoint?.markerTitle ?? Self.navigationAnnouncement(
                destination: point.time, duration: projectDuration, inMarker: inMarker,
                outMarker: outMarker, frameRate: projectFrameRate, editPoint: editPoint,
                includeTimecode: AppPreferences.timecodeFeedback == .whenStopped))
        }
        objectWillChange.send()
        updateAccessibilityValues(timecode: spokenTimecode(at: currentTime))
    }

    private func refreshAccessibilityTimecode() {
        guard player.rate == 0, !isScrubbing, !isSteppingFrames else { return }
        let value = spokenTimecode(at: currentTime)
        updateAccessibilityValues(timecode: value)
    }

    func spokenTimecode(at time: ProjectTime) -> String {
        if AppPreferences.timecodeStyle == .frames {
            return "Frame \(JumpToTimeInput.frameNumber(seconds: time.seconds, rate: projectFrameRate))"
        }
        return AppPreferences.spokenTimecode(seconds: time.seconds, frameRate: projectFrameRate)
    }

    func refreshAccessibilityValueForFocus() {
        guard player.rate == 0, !isScrubbing, !isSteppingFrames else { return }
        let value = spokenTimecode(at: currentTime)
        updateAccessibilityValues(timecode: value)
    }

    private func updateAccessibilityValues(timecode: String) {
        // A navigation description belongs to the playhead's value only.
        // Timecode controls and video-frame descriptions continue to expose time.
        if seekRequest == nil, let point = navigationPoint,
           abs(currentTime.seconds - point.time.seconds) >= 0.5 / max(projectFrameRate, 1) {
            navigationPoint = nil
        }
        let playheadValue = navigationPoint?.title ?? AppPreferences.playheadValue(timecode)
        if accessibilityTimecodeLabel != timecode { accessibilityTimecodeLabel = timecode }
        if playheadAccessibilityValue != playheadValue { playheadAccessibilityValue = playheadValue }
    }

    var currentTimecodeForAnnouncement: String {
        AppPreferences.spokenTimecode(
            seconds: (frameStepPosition ?? currentTime).seconds,
            frameRate: projectFrameRate
        )
    }

    func announceCurrentTimecode() {
        guard canControlPlayback else { return }
        announce(currentTimecodeForAnnouncement)
    }

    private func announceCurrentTimecodeOnDemand() {
        guard AppPreferences.timecodeFeedback == .onDemand else { return }
        announce(AppPreferences.spokenTimecode(
            seconds: (frameStepPosition ?? currentTime).seconds,
            frameRate: projectFrameRate
        ))
    }

    private func announce(_ message: String) {
        guard !AudioCaptureSession.suppressesAnnouncements else { return }
        if let announcementHandler { announcementHandler(message); return }
        guard let app = NSApp else { return }
        let element: Any = app.keyWindow?.contentView ?? app
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    nonisolated static func accessibilityTimeLabel(
        time: ProjectTime,
        showingFrames: Bool,
        frameRate: Double
    ) -> String {
        AppPreferences.spokenTimecode(
            seconds: time.seconds,
            frameRate: frameRate,
            verbosity: showingFrames ? .frames : nil
        )
    }

    nonisolated static func accessibilityTimeValue(
        time: ProjectTime,
        showingFrames: Bool,
        frameRate: Double,
        navigationCallout: String?
    ) -> String {
        navigationCallout ?? accessibilityTimeLabel(
            time: time,
            showingFrames: showingFrames,
            frameRate: frameRate
        )
    }

    nonisolated static func accessibilityTimecodeValue(
        time: ProjectTime,
        frameRate: Double,
        verbosity: TimecodeVerbosity,
        navigationCallout: String?
    ) -> String {
        if let navigationCallout { return navigationCallout }
        return AppPreferences.spokenTimecode(
            seconds: time.seconds,
            frameRate: frameRate,
            verbosity: verbosity
        )
    }

    nonisolated static func frameStepDestination(
        current: ProjectTime,
        duration: ProjectTime,
        frameRate: Double,
        forward: Bool,
        frames: Int = 1
    ) -> ProjectTime {
        let frameDuration = ProjectTime(seconds: Double(max(frames, 1)) / max(frameRate, 1))
        return forward
            ? min(current + frameDuration, duration)
            : max(current - frameDuration, .zero)
    }

    nonisolated static func playbackFractionStep(
        duration: ProjectTime,
        frameRate: Double
    ) -> Double {
        guard duration > .zero else { return 1 }
        return min(max(1 / (duration.seconds * max(frameRate, 1)), 0.000_001), 1)
    }

    nonisolated static func validExportRange(
        inMarker: ProjectTime?,
        outMarker: ProjectTime?
    ) -> ProjectTimeRange? {
        guard let inMarker, let outMarker, inMarker < outMarker else { return nil }
        return ProjectTimeRange(start: inMarker, duration: outMarker - inMarker)
    }

    nonisolated static func navigationAnnouncement(
        destination: ProjectTime,
        duration: ProjectTime,
        inMarker: ProjectTime?,
        outMarker: ProjectTime?,
        frameRate: Double,
        editPoint: ProjectEditPoint? = nil,
        includeTimecode: Bool = true
    ) -> String {
        let pointName: String
        if let markerTitle = editPoint?.markerTitle {
            pointName = markerTitle
        } else if destination == .zero {
            pointName = "Start"
        } else if destination == duration {
            pointName = "End"
        } else if destination == inMarker {
            pointName = "In"
        } else if destination == outMarker {
            pointName = "Out"
        } else {
            pointName = editPoint?.spokenName ?? "Edit point"
        }
        guard includeTimecode else { return pointName }
        var timeLabel = accessibilityTimeLabel(
            time: destination,
            showingFrames: false,
            frameRate: frameRate
        )
        let zeroMilliseconds = ", 0 milliseconds"
        if timeLabel.hasSuffix(zeroMilliseconds) {
            timeLabel.removeLast(zeroMilliseconds.count)
        }
        return "\(pointName), \(timeLabel)"
    }

    nonisolated static func editPoints(
        in project: TrimatoProject,
        trackID: UUID? = nil
    ) -> [ProjectEditPoint] {
        var points: [ProjectTime: ProjectEditPoint] = [:]
        points[.zero] = ProjectEditPoint(time: .zero, hasVideo: false, hasAudio: false)
        points[project.duration] = ProjectEditPoint(
            time: project.duration,
            hasVideo: false,
            hasAudio: false
        )

        func add(_ time: ProjectTime, kind: TimelineTrackKind, captionText: String? = nil,
                 clipName: String? = nil, recordingPurpose: RecordingPurpose? = nil) {
            var point = points[time] ?? ProjectEditPoint(
                time: time,
                hasVideo: false,
                hasAudio: false
            )
            if kind == .video {
                point.hasVideo = true
            } else if kind == .audio {
                point.hasAudio = true
            } else if let captionText {
                point.captionText = captionText
            }
            point.clipName = clipName
            point.recordingPurpose = recordingPurpose
            points[time] = point
        }

        let selectedTrack = trackID.flatMap(project.track(id:))
            ?? project.tracks.first(where: { $0.role == .primaryVideo })
            ?? project.tracks.first(where: { $0.role == .primaryAudio })
            ?? project.orderedTimelineTracks.first

        if let track = selectedTrack {
            func purpose(for clip: TimelineClip) -> RecordingPurpose? {
                guard track.kind == .audio else { return nil }
                return track.recordingPurpose ?? project.asset(id: clip.assetID)?.recordingPurpose
            }
            // Add ends first so the clip beginning at a shared cut supplies its name,
            // regardless of the order in which the clips are stored.
            for clip in track.clips {
                add(clip.visibleTimelineEnd, kind: track.kind, clipName: clip.displayName, recordingPurpose: purpose(for: clip))
            }
            for clip in track.clips {
                add(clip.visibleTimelineStart, kind: track.kind, clipName: clip.displayName, recordingPurpose: purpose(for: clip))
            }
            for marker in track.markers {
                points[marker.time] = ProjectEditPoint(time: marker.time, hasVideo: false, hasAudio: false, markerTitle: marker.title)
            }
            for cue in track.captionCues {
                add(cue.start, kind: .captions, captionText: cue.text)
            }
        } else {
            var cursor = ProjectTime.zero
            for clip in project.primaryTimeline {
                add(cursor, kind: .video, clipName: clip.displayName)
                cursor = cursor + clip.duration
                add(cursor, kind: .video, clipName: clip.displayName)
            }
        }
        return points.values
            .filter { $0.time >= .zero && $0.time <= project.duration }
            .sorted { $0.time < $1.time }
    }

    nonisolated static func videoEnd(in project: TrimatoProject) -> ProjectTime {
        project.tracks
            .filter { $0.kind == .video }
            .map(\.end)
            .max() ?? .zero
    }

    var createMarker: ((ProjectTime) -> Void)?
    var createChapter: ((ProjectTime) -> Void)?
    var editMarkerAtPlayhead: (() -> Bool)?
    var deleteMarkerAtPlayhead: (() -> Bool)?

    var precisePlayhead: ProjectTime {
		isPlaying && !awaitingPreview ? ProjectTime(player.currentTime()) : currentTime
    }

    private func setupKeyEventMonitor() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleEditorKeyEvent(event)
        }
    }

    func handleEditorKeyEvent(_ event: NSEvent) -> NSEvent? {
		if NumericValueSlider.owns(event) { return event }
        if let window = cuttingBoardKeyboardWindow, event.window !== window { return event }
        // Effect buttons own Delete; it must not remove a timeline marker.
        if cuttingBoardKeyboardWindow != nil, cuttingBoardEffectControlFocused,
           event.keyCode == 51 || event.keyCode == 117 { return event }
        // Native controls in the Cutting Board own Space when focused.
        if cuttingBoardKeyboardWindow != nil, event.charactersIgnoringModifiers == " ",
           (cuttingBoardEffectControlFocused || ClipEditorKeyboardRouting.focusedControlReservesSpace(in: event.window)) {
            return event
        }

        // Once this editor consumes a marker press, it owns its repeats and
        // release even if focus or modifiers change before the key comes up.
        if markerKeyDown == event.keyCode {
            if event.type == .keyUp {
                markerKeyDown = nil
                return nil
            }
            if event.type == .keyDown, event.isARepeat { return nil }
        }
        guard NSApp.modalWindow == nil,
              !self.isEditingText(in: event.window) else { return event }

		let commandsActive = keyboardCommandsAreActive?() == true
		let timelineActive = TimelineKeyboardFocus.isInTimeline
		#if DEBUG
		if event.type == .keyDown, !event.isARepeat, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
			[49, 38, 40, 37].contains(event.keyCode), let window = event.window, editorPlayhead?.window === window {
			TimelineFocusDiagnostics.record("editor-transport active=\(commandsActive) timeline=\(timelineActive) playable=\(canControlPlayback) \(TimelineFocusDiagnostics.windowState(window))")
		}
		#endif
		guard commandsActive, !timelineActive else { return event }

        if playbackPreviewRange != nil {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let arrow = event.keyCode == 123 || event.keyCode == 124
            let transport = [49, 115, 119].contains(event.keyCode)
                || ["j", "k", "l", "t"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
            guard (modifiers.isEmpty && (arrow || transport)) || (modifiers == .shift && arrow) else {
                return event
            }
        }

        guard self.canControlPlayback else {
            return Self.recognizesEditorKeyboardCommand(
                type: event.type,
                keyCode: event.keyCode,
                character: event.charactersIgnoringModifiers,
                modifiers: event.modifierFlags
            ) ? nil : event
        }

        let commandSet: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let modifiers = event.modifierFlags.intersection(commandSet)
        let unmodified = event.modifierFlags.intersection([.command, .control, .option]).isEmpty

        switch event.type {
        case .keyDown:
            if modifiers.isEmpty || modifiers == .option,
               !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "m" {
                markerKeyDown = event.keyCode
                if modifiers == .option { self.createChapter?(self.precisePlayhead) }
                else { self.createMarker?(self.precisePlayhead) }
                return nil
            }
            if modifiers.isEmpty {
                if event.charactersIgnoringModifiers == ";" {
                    if !event.isARepeat { self.goToPreviousEdit() }
                    return nil
                }
                if event.charactersIgnoringModifiers == "'" {
                    if !event.isARepeat { self.goToNextEdit() }
                    return nil
                }
            }
            if modifiers.isEmpty, !event.isARepeat {
                if event.keyCode == 36, self.editMarkerAtPlayhead?() == true { return nil }
                if event.keyCode == 51, self.deleteMarkerAtPlayhead?() == true { return nil }
            }
            if modifiers == [.command, .option] {
                if let offset = Self.trackSelectionOffset(
                    keyCode: event.keyCode,
                    commandAndOptionOnly: true
                ) {
                    if !event.isARepeat { self.selectAdjacentTrack?(offset) }
                    return nil
                }
            }
            if modifiers == .command {
                if let edge = Self.trimEdge(
                    character: event.charactersIgnoringModifiers,
                    commandOnly: true
                ) {
                    if !event.isARepeat {
                        if edge == .head { self.trimActiveClipStartToPlayhead() }
                        else { self.trimActiveClipEndToPlayhead() }
                    }
                    return nil
                }
                switch event.keyCode {
                case 123:
                    if !event.isARepeat { self.goToPreviousEdit() }
                    return nil
                case 124:
                    if !event.isARepeat { self.goToNextEdit() }
                    return nil
                case 126:
                    if !event.isARepeat { self.goToStart() }
                    return nil
                case 125:
                    if !event.isARepeat { self.goToEnd() }
                    return nil
                default:
                    break
                }
                if event.charactersIgnoringModifiers?.lowercased() == "b" {
                    if !event.isARepeat { self.bladeAtPlayhead?() }
                    return nil
                }
                if event.charactersIgnoringModifiers?.lowercased() == "t" {
                    if !event.isARepeat { self.standardTransition?() }
                    return nil
                }
            }
            if modifiers == .shift, event.keyCode == 123 || event.keyCode == 124 {
                if event.keyCode == 123 { self.stepBackward(frames: 10) }
                else { self.stepForward(frames: 10) }
                return nil
            }
            if modifiers.isEmpty, event.keyCode == 115 || event.keyCode == 119 {
                if !event.isARepeat {
                    if event.keyCode == 115 { self.goToStart() }
                    else { self.goToEnd() }
                }
                return nil
            }
            switch event.keyCode {
            case 49:
                guard unmodified else { return event }
                if !event.isARepeat { self.togglePlayback() }
                return nil
            case 123:
                guard unmodified else { return event }
                event.isARepeat ? self.arrowHeld(forward: false) : self.stepBackward()
                return nil
            case 124:
                guard unmodified else { return event }
                event.isARepeat ? self.arrowHeld(forward: true) : self.stepForward()
                return nil
            default:
                break
            }
            guard !event.isARepeat, unmodified else { return event }
            if let edge = Self.absolutePositioningEdge(
                character: event.charactersIgnoringModifiers,
                unmodified: true
            ) {
                if edge == .head { self.positionActiveClipHead?() }
                else { self.positionActiveClipTail?() }
                return nil
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "g":
                guard modifiers.isEmpty else { return event }
                self.openGenerator?()
                return nil
            case "c": self.openClipAtPlayhead?(); return nil
            case "x": self.quickCrossTransition?(); return nil
            case "f": self.quickFade?(); return nil
            case "t":
                self.announceCurrentTimecode()
                return nil
            case "i": self.markIn(); return nil
            case "o": self.markOut(); return nil
            case "j": self.pressJ(); return nil
            case "k": self.pressK(); return nil
            case "l": self.pressL(); return nil
            default: return event
            }
        case .keyUp:
            guard unmodified else { return event }
            switch event.keyCode {
            case 123, 124:
                self.arrowKeyUp()
                return nil
            default:
                return event
            }
        default:
            return event
        }
    }

    nonisolated static func recognizesEditorKeyboardCommand(
        type: NSEvent.EventType,
        keyCode: UInt16,
        character: String?,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        let commandSet: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let relevantModifiers = modifiers.intersection(commandSet)
        let unmodified = modifiers.intersection([.command, .control, .option]).isEmpty

        if type == .keyUp {
            return unmodified && (keyCode == 123 || keyCode == 124)
        }
        guard type == .keyDown else { return false }
        if relevantModifiers == [.command, .option] {
            return keyCode == 125 || keyCode == 126
        }
        let key = character?.lowercased()
        if relevantModifiers == .option { return key == "m" }
        if relevantModifiers == .command {
            return [123, 124, 125, 126].contains(keyCode)
                || key == "[" || key == "]" || key == "b" || key == "t"
        }
        guard unmodified else { return false }
        if [115, 119].contains(keyCode) { return relevantModifiers.isEmpty }
        if keyCode == 49 || keyCode == 123 || keyCode == 124 { return true }
        if ["g", "m", ";", "'"].contains(key ?? "") { return relevantModifiers.isEmpty }
        return ["[", "]", "c", "x", "f", "t", "i", "o", "j", "k", "l"].contains(key)
    }

    nonisolated static func trackSelectionOffset(
        keyCode: UInt16,
        commandAndOptionOnly: Bool
    ) -> Int? {
        guard commandAndOptionOnly else { return nil }
        if keyCode == 126 { return -1 }
        if keyCode == 125 { return 1 }
        return nil
    }

    nonisolated static func absolutePositioningEdge(
        character: String?,
        unmodified: Bool
    ) -> TimelineClipPositionEdge? {
        guard unmodified else { return nil }
        if character == "[" { return .head }
        if character == "]" { return .tail }
        return nil
    }

    nonisolated static func trimEdge(
        character: String?,
        commandOnly: Bool
    ) -> TimelineClipPositionEdge? {
        guard commandOnly else { return nil }
        if character == "[" { return .head }
        if character == "]" { return .tail }
        return nil
    }

    private func isEditingText(in window: NSWindow?) -> Bool {
        guard let textView = window?.firstResponder as? NSTextView else { return false }
        return textView.isEditable
    }
}

/// Clock-only changes must not invalidate the surrounding project workspace.
@MainActor final class ProjectPlaybackClock: ObservableObject {
	@Published var preparationRevision = 0
    @Published private(set) var isMoving = false

    func updateMotion(_ moving: Bool) {
        if isMoving != moving { isMoving = moving }
    }

    @Published var time = ProjectTime.zero
    @Published var frame = 0
    @Published var timecode = "00:00:00.000"

    func update(_ position: ProjectTime, frameRate: Double) {
        if time != position { time = position }
        let nextFrame = JumpToTimeInput.frameNumber(seconds: position.seconds, rate: frameRate)
        if frame != nextFrame { frame = nextFrame }
        let nextTimecode = ProjectTimecodeFormatter.string(position)
        if timecode != nextTimecode { timecode = nextTimecode }
    }
}

extension ProjectPlayerViewModel {
    /// Source overview only: live mixer settings never require waveform analysis.
    func waveformAsset() -> AVAsset? {
        player.currentItem?.asset.copy() as? AVAsset
    }
}
