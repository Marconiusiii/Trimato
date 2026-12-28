import AVFoundation
import AppKit
import Combine
import UniformTypeIdentifiers
import OSLog

enum StandaloneProjectCreationError: LocalizedError {
    case clipNotReady

    var errorDescription: String? {
        "Wait for the clip to finish preparing and set a valid selection before creating a project."
    }
}

enum AudioPreviewPlaybackError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        "The processed audio preview could not be prepared for playback."
    }
}

nonisolated enum ClipEditorKeyboardRouting {
    static func reservesArrowKeys(accessibilityIdentifier: String?, accessibilityActions: [String]) -> Bool {
        ClipEditorAccessibilityIdentifier.isAudioSlider(accessibilityIdentifier) &&
            accessibilityActions.contains("AXIncrement") &&
            accessibilityActions.contains("AXDecrement")
    }

    static func reservesSpace(isEditableText: Bool, accessibilityActions: [String]) -> Bool {
        isEditableText || accessibilityActions.contains("AXPress")
    }

    @MainActor
    static func focusedControlReservesSpace(in window: NSWindow?) -> Bool {
        let resolvedWindow = window ?? NSApp.keyWindow
        let isEditableText = (resolvedWindow?.firstResponder as? NSTextView)?.isEditable == true
        if isEditableText { return true }
        return reservesSpace(
            isEditableText: false,
            accessibilityActions: focusedAccessibilityInfo().actions
        )
    }

    @MainActor
    static func focusedControlReservesArrowKeys() -> Bool {
        let info = focusedAccessibilityInfo()
        return reservesArrowKeys(
            accessibilityIdentifier: info.identifier,
            accessibilityActions: info.actions
        )
    }

    @MainActor
    private static func focusedAccessibilityInfo() -> (identifier: String?, actions: [String]) {
        guard let focusedElement = NSApp.accessibilityFocusedUIElement as? NSObject else {
            return (nil, [])
        }
        let actionSelector = NSSelectorFromString("accessibilityActionNames")
        let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
        let identifier = focusedElement.responds(to: identifierSelector)
            ? focusedElement.value(forKey: "accessibilityIdentifier") as? String
            : nil
        guard focusedElement.responds(to: actionSelector) else { return (identifier, []) }
        let rawActions: [String]
        if let actions = focusedElement.value(forKey: "accessibilityActionNames") as? [NSAccessibility.Action] {
            rawActions = actions.map(\.rawValue)
        } else {
            rawActions = focusedElement.value(forKey: "accessibilityActionNames") as? [String] ?? []
        }
        return (identifier, rawActions)
    }
}

nonisolated enum ClipEditorAccessibilityIdentifier {
    static let playhead = "trimato.clip-editor.playhead"
    private static let audioSliderPrefix = "trimato.clip-editor.audio-slider."

    static func audioSlider(_ name: String) -> String {
        audioSliderPrefix + name
    }

    static func isAudioSlider(_ identifier: String?) -> Bool {
        identifier?.hasPrefix(audioSliderPrefix) == true
    }
}

@MainActor
enum StandaloneClipProjectBuilder {
    static func build(
        asset: MediaAssetRecord,
		timelineSegments: [SourceSegment], filters: [ClipFilter] = [], mix: StandaloneClipMix? = nil,
		captions: [CaptionCue] = []
    ) throws -> TrimatoProject {
        var project = TrimatoProject(name: "\(asset.name) Project")
        project.media.append(asset)
		let id = try project.append(asset: asset, segments: timelineSegments)
		try project.appendCaptions(captions, to: id)
        if !filters.isEmpty { try project.setClipEffects(id: id, audio: nil, filters: filters) }
        if let mix, let index = project.tracks.firstIndex(where: { $0.clips.contains(where: { $0.id == id }) }) {
            project.tracks[index].mix = mix.track
            project.tracks[index].isMuted = mix.isMuted
            project.masterVolumeDB = mix.masterVolumeDB
        }
        return project
    }
}

final class VideoPlayerViewModel: ObservableObject {
    struct TimelinePoint: Equatable {
        enum Kind: Int, Equatable {
            case start
            case inMarker
            case outMarker
            case edit
			case caption
            case end

            var spokenName: String {
                switch self {
                case .start: "Start"
                case .inMarker: "In"
                case .outMarker: "Out"
                case .edit: "Edit point"
				case .caption: "Caption"
                case .end: "End"
                }
            }
        }

        let kind: Kind
        let time: CMTime
        var editNumber: Int? = nil
		var caption: String?
		var spokenName: String {
			if let caption {
				let label = "Caption: \(caption)"
				if kind == .caption { return label }
				let name = editNumber.map { "Edit Point \($0)" }
				return [kind == .edit ? nil : kind.spokenName, name, label].compactMap { $0 }.joined(separator: ", ")
			}
            guard let editNumber else { return kind.spokenName }
            let name = "Edit Point \(editNumber)"
            return kind == .edit ? name : "\(kind.spokenName), \(name)"
        }
    }

    let player = AVPlayer()

    let playbackClock = ClipPlaybackClock()
    var displayTimecode: String {
        get { playbackClock.timecode }
        set { if playbackClock.timecode != newValue { playbackClock.timecode = newValue } }
    }
    @Published var isPlaying: Bool = false
    @Published var playbackRate: Float = 0
    @Published var duration: Double = 0
    var currentTime: Double {
        get { playbackClock.time }
        set { if playbackClock.time != newValue { playbackClock.time = newValue } }
    }
    @Published private(set) var sourceFilename: String?
    @Published private(set) var hasMedia = false
    @Published private(set) var standaloneMix: StandaloneClipMix?
    private var standaloneMixProcessor: TrackMixProcessor?
    private var stereoEditingAsset: AVAsset?
    private var stereoEditingFile: URL?
    @Published private(set) var hasVideo = false
    @Published private(set) var waveformSamples: [Float] = []
    @Published private(set) var isPreparingWaveform = false
    @Published var showingFrames: Bool = AppPreferences.timecodeStyle == .frames
    var currentFrame: Int {
        get { playbackClock.frame }
        set { if playbackClock.frame != newValue { playbackClock.frame = newValue } }
    }
    @Published private(set) var accessibilityTimecodeLabel: String = AppPreferences.spokenTimecode(seconds: 0, frameRate: 30)
    @Published private(set) var inMarker: CMTime?
    @Published private(set) var outMarker: CMTime?
    @Published private(set) var playsInOutRange = false
    private var markerCommandObservation: AnyCancellable?

    var isActiveCuttingBoard: Bool { keyboardCommandsAreActive?() == true }
    var canClearMarkers: Bool {
        hasMedia && !isLoadingMedia && !isExporting && !isApplyingEdit &&
            NSApp.modalWindow == nil && NSApp.keyWindow?.attachedSheet == nil
    }
    var canPlayInOutRange: Bool { Self.validExportRange(inMarker: inMarker, outMarker: outMarker) != nil }

    func setPlaysInOutRange(_ enabled: Bool) {
        playsInOutRange = enabled && canPlayInOutRange
        updatePlaybackBounds()
    }

    var markedPlaybackRange: CMTimeRange? {
        playsInOutRange ? Self.validExportRange(inMarker: inMarker, outMarker: outMarker) : nil
    }

    @Published private(set) var isExporting = false
    private(set) var exportFailureTitle = ExportFailureTitle(text: "Clip Could Not Be Exported")
    @Published private(set) var exportStatus: String?
    @Published private(set) var exportErrorMessage: String?
    @Published private(set) var mediaOpenErrorMessage: String?
    @Published private(set) var isPresentingExportPanel = false
    @Published private(set) var isLoadingMedia = false
    @Published private(set) var mediaStatus: String?
    @Published private(set) var mediaProgress: Double?
    @Published private(set) var mediaFilename = ""
    @Published private(set) var mediaPreparationOutcome = OperationProgressOutcome.completed
    @Published private(set) var isApplyingEdit = false
    @Published var editPointInput: ClipEditPointInput?
    private weak var editPointUndoManager: UndoManager?
    @Published private(set) var projectSourceSegments: [SourceSegment] = []
    @Published private(set) var placementSourceSegments: [SourceSegment] = []

    var isPreparingMedia: Bool { isLoadingMedia }

    private var frameRate: Float = 0
    private var minFrameDuration: CMTime = .invalid  // exact frame duration from track
    private var mediaDuration: CMTime = .zero
    private var originalMediaDuration: CMTime = .zero
    var effectControlFocused = false
    private(set) var silenceEditGeneration = UUID()
    private var mediaSource: MediaSource?
    private var hasSpatialAudio = false
	let captions = ClipCaptionSession()
	private var captionReadingObservation: AnyCancellable?
	@Published private(set) var visibleCaptions: [CaptionCue] = []
	private(set) var editTimeline: ClipEditTimeline? {
		didSet {
			captions.limit = ProjectTime(originalMediaDuration)
			captions.update(editTimeline?.sourceRanges ?? [])
		}
	}

	func exportBoardCaptions() {
		guard let window = NSApp.keyWindow else { return }
		let range = Self.validExportRange(inMarker: inMarker, outMarker: outMarker)
		captions.export(name: clipExportBaseName ?? "Captions", range: range.map(ProjectTimeRange.init),
			valid: range != nil || (inMarker == nil && outMarker == nil), owner: exportProjectContext(window)) {
			[weak self, inMarker, outMarker] in
			self?.inMarker == inMarker && self?.outMarker == outMarker
		}
	}
    private var basePlaybackAsset: AVAsset?
    private var activeAudioPreviewURL: URL?
    private var filteredPreviewIsAudio: Bool?
    private var editedFrameTimestamps: [CMTime] = []
    private var frameWindowIndex: FrameWindowIndex?
    private var frameWindowTask: Task<Void, Never>?
    private var frameWindowRequest = UUID()
    private var queuedFrameSteps: [(Bool, Int, (CMTime) -> Void)] = []
    private var proxyURL: URL?
    private var timeObserver: Any?
    private var rateObserver: AnyCancellable?
    private var keyEventMonitor: Any?
    private var keyboardCommandsAreActive: (() -> Bool)?
    private var createProjectFromClipAction: (() -> Void)?
    var isPlayheadMoving: Bool { player.rate != 0 || isScrubbing || isSteppingFrames }

    private var isScrubbing = false {
        didSet { playbackClock.updateMotion(isPlayheadMoving) }
    }
    private var scrubTask: Task<Void, Never>?
    let frameAudioPreview = FrameAudioPreview()
    private let frameSeeker = FrameSeekCoordinator()
    private var frameStepPosition: CMTime?
    private var exportTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private let waveformPreferences: UserDefaults
    private var timecodePreferenceObservation: AnyCancellable?
    private var timecodePreference = TimecodePresentationPreference()
    private var waveformPreferenceObservation: AnyCancellable?
    @Published private(set) var showsAudioWaveforms: Bool
    private var waveformTask: Task<Void, Never>?
    private var sourceWaveform: AudioWaveformData?
    private var editTask: Task<Void, Never>?
    private var editID: UUID?
    private var loadID: UUID?
    private var announcedImportProgress = 0
    private var isSteppingFrames = false {
        didSet { playbackClock.updateMotion(isPlayheadMoving) }
    }
    private var arrowHolding = false
    // JKL state: 0=paused, +N=forward at jklSpeeds[N-1], -N=backward at jklSpeeds[N-1]
    private var navigationRequest: UUID?
    private let announcementHandler: ((String) -> Void)?
	private let exportProgressPresenter: (any ClipPreviewProgressPresenting)?
	private let exportCompletionFeedback: ((String) -> Void)?
    private var pendingPlaybackStart: UUID?
    private var jklIndex = 0
    private let jklSpeeds: [Float] = [1, 2, 4, 8, 16]

	init(waveformPreferences: UserDefaults = .standard, announcementHandler: ((String) -> Void)? = nil,
		exportProgressPresenter: (any ClipPreviewProgressPresenting)? = nil,
		exportCompletionFeedback: ((String) -> Void)? = nil) {
		self.exportProgressPresenter = exportProgressPresenter
		self.exportCompletionFeedback = exportCompletionFeedback
        self.announcementHandler = announcementHandler
		self.waveformPreferences = waveformPreferences
		showsAudioWaveforms = AppPreferences.showAudioWaveforms(in: waveformPreferences)
		captionReadingObservation = captions.$reading.dropFirst().sink { [weak self] _ in
			self?.objectWillChange.send()
		}
        waveformPreferenceObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshWaveformPreference() }

        timecodePreferenceObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshTimecodePreference() }

        // Disable stall-avoidance so play() starts outputting audio immediately after a seek.
        // This is essential for short audio preview windows during frame stepping.
        AudioOutputManager.shared.register(player)
        player.automaticallyWaitsToMinimizeStalling = false
        setupTimeObserver()
        setupRateObserver()
        setupKeyEventMonitor()
    }

    deinit {
        scrubTask?.cancel()
        exportTask?.cancel()
        loadTask?.cancel()
        waveformID = UUID()
        waveformTask?.cancel()
        editTask?.cancel()
        editID = nil
        removeActiveAudioPreview()
        removeStereoEditingFile()
        ProxyMediaManager.removeProxy(at: proxyURL)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let keyEventMonitor { NSEvent.removeMonitor(keyEventMonitor) }
    }

    // MARK: - Public

    func scopeKeyboardCommands(to isActive: @escaping () -> Bool) {
        keyboardCommandsAreActive = isActive
        ClipEditorCommandRouter.shared.registerPlayer(self)
        markerCommandObservation = objectWillChange.sink { [weak self] _ in
            guard self?.isActiveCuttingBoard == true else { return }
            ClipEditorCommandRouter.shared.objectWillChange.send()
        }
    }

    func configureCreateProjectFromClipAction(_ action: @escaping () -> Void) {
        createProjectFromClipAction = action
    }

    var playheadAccessibilityValue: String { AppPreferences.playheadValue(accessibilityTimecodeLabel) }

    var inMarkerDisplay: String {
        guard let inMarker else { return "Not set" }
        return AppPreferences.passiveTimecode(seconds: inMarker.seconds)
    }

    var playbackFractionStep: Double {
        Self.playbackFractionStep(
            duration: duration,
            frameRate: Double(frameRate)
        )
    }

    nonisolated static func playbackFractionStep(duration: Double, frameRate: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 1 }
        let timeStep = frameRate.isFinite && frameRate > 0 ? 1 / frameRate : 0.1
        return min(max(timeStep / duration, 0.000_001), 1)
    }

    var outMarkerDisplay: String {
        guard let outMarker else { return "Not set" }
        return AppPreferences.passiveTimecode(seconds: outMarker.seconds)
    }

    var canExport: Bool {
        guard hasMedia, clipEffectsReady, !isExporting, !isPresentingExportPanel, !isApplyingEdit else { return false }
        if inMarker == nil, outMarker == nil { return true }
        return Self.validExportRange(inMarker: inMarker, outMarker: outMarker) != nil
    }

    var showsWaveformExport: Bool { mediaSource?.hasAudio == true }

    var canExportWaveform: Bool {
        guard showsWaveformExport, hasMedia, standaloneMix == nil || clipEffectsReady, !isLoadingMedia, !isExporting,
              !isPresentingExportPanel, !isApplyingEdit, let editTimeline else { return false }
        return !WaveformImageExporter.sourceRanges(in: editTimeline, inMarker: inMarker, outMarker: outMarker).isEmpty
    }

    func setStandaloneMix(_ value: StandaloneClipMix, undoManager: UndoManager?) {
        let mix = value.normalized
        guard let previous = standaloneMix, previous != mix else { return }
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] model in
            model.setStandaloneMix(previous, undoManager: undoManager)
        }
        undoManager?.setActionName("Adjust Clip Mix")
        standaloneMix = mix
        standaloneMixProcessor?.update(mix.matrix)
    }

    var canDeleteSelection: Bool {
        Self.validExportRange(inMarker: inMarker, outMarker: outMarker) != nil &&
            hasMedia && !isExporting && !isApplyingEdit
    }

    var canCreateProjectFromClip: Bool {
		hasMedia && !isLoadingMedia && !isExporting && !isApplyingEdit && !captions.reading && !placementSourceSegments.isEmpty
    }

    var audioPreviewSegments: [SourceSegment] {
        projectSourceSegments
    }

    func updateCuttingBoardFile(_ file: inout CuttingBoardFile, effects: [ClipFilter]) {
        guard hasMedia else { return }
        let full = ProjectTimeRange(start: .zero, duration: ProjectTime(originalMediaDuration))
        let ranges = projectSourceSegments.map(\.sourceRange)
        file.segments = ranges == [full] ? nil : ranges
        file.inPoint = inMarker.map(ProjectTime.init)
        file.outPoint = outMarker.map(ProjectTime.init)
        file.effects = effects
        file.audioMix = standaloneMix == .neutral ? nil : standaloneMix
    }

    func standaloneSourceRecord() async throws -> MediaAssetRecord {
        guard hasMedia, let mediaSource else { throw StandaloneProjectCreationError.clipNotReady }
        let originalURL = mediaSource.originalURL
        let originalAsset = mediaSource.originalAsset
        let duration = try await originalAsset.load(.duration)
        guard duration.isValid, duration.isNumeric, duration > .zero else {
            throw MediaSourceError.unreadable("The selected media does not have a usable duration.")
        }
        let videoTrack = try await originalAsset.loadTracks(withMediaType: .video).first
        let displayedSize: CGSize?
        let sourceFrameRate: Float?
        if let videoTrack {
            let naturalSize = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            displayedSize = naturalSize.applying(transform)
            sourceFrameRate = try await videoTrack.load(.nominalFrameRate)
        } else {
            displayedSize = nil
            sourceFrameRate = nil
        }
        return MediaAssetRecord(name: originalURL.deletingPathExtension().lastPathComponent,
            originalPath: originalURL.path, duration: ProjectTime(duration),
            naturalWidth: displayedSize.map { Int(abs($0.width.rounded())) },
            naturalHeight: displayedSize.map { Int(abs($0.height.rounded())) },
            frameRate: sourceFrameRate.flatMap { $0 > 0 ? Double($0) : nil },
            hasAudio: mediaSource.hasAudio, sourceEdit: projectSourceSegments)
    }

    func makeProjectFromCurrentClip(filters: [ClipFilter] = []) async throws -> TrimatoProject {
        guard canCreateProjectFromClip, let mediaSource else { throw StandaloneProjectCreationError.clipNotReady }
        let originalURL = mediaSource.originalURL
		try Task.checkCancellation()
		let segments = placementSourceSegments
		let projectCaptions = captions.projectCues(segments)
		let mix = standaloneMix
		var asset = try await standaloneSourceRecord()
		try Task.checkCancellation()
        let fingerprint = try MediaCacheManager.sourceFingerprint(for: originalURL)
        let bookmark = try? originalURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: [.fileResourceIdentifierKey],
            relativeTo: nil
        )

        let playbackMode: ProjectMediaPlaybackMode
        let proxyCacheKey: UUID?
        switch mediaSource.mode {
        case .nativePassthrough:
            playbackMode = .nativePassthrough
            proxyCacheKey = nil
        case .nativePlaybackMP4Export:
            playbackMode = .nativeMP4Export
            proxyCacheKey = nil
        case .proxyPlaybackMP4Export:
            let cacheKey = UUID()
            _ = try await MediaCacheManager.shared.adoptProxy(
                at: mediaSource.playbackURL,
                cacheKey: cacheKey,
                fingerprint: fingerprint
            )
            playbackMode = .cachedProxy
            proxyCacheKey = cacheKey
        }

        asset.bookmarkData = bookmark
        asset.playbackMode = playbackMode
        asset.proxyCacheKey = proxyCacheKey
        asset.sourceFingerprint = fingerprint
		try Task.checkCancellation()
		return try StandaloneClipProjectBuilder.build(
			asset: asset, timelineSegments: segments, filters: filters, mix: mix, captions: projectCaptions
		)
    }

    var canTrimStart: Bool {
        hasMedia && !isExporting && !isApplyingEdit &&
            CMTimeCompare(effectivePlayheadTime, .zero) > 0
    }

    var canTrimEnd: Bool {
        hasMedia && !isExporting && !isApplyingEdit &&
            CMTimeCompare(effectivePlayheadTime, mediaDuration) < 0
    }

    func load(
        url: URL,
        sourceSegments: [SourceSegment]? = nil,
        preparedSource: MediaSource? = nil,
        initialInMarker: ProjectTime? = nil,
        initialOutMarker: ProjectTime? = nil,
		initialPosition: ProjectTime? = nil,
        restoringClipFile: Bool = false,
        relinkingOriginalFilename: String? = nil,
        audioOnly: Bool = false,
        initialStandaloneMix: StandaloneClipMix? = nil,
        loaded: (@MainActor () -> Void)? = nil
    ) {
		captions.useProjectCaptions([])
		captions.remove()
		captions.changed = { [weak self] cues in self?.visibleCaptions = cues }
		sourceFilename = url.lastPathComponent
        loadID = nil
        loadTask?.cancel()
        waveformID = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        sourceWaveform = nil
        waveformSamples = []
        isPreparingWaveform = false
        editTask?.cancel()
        editTask = nil
        editID = nil
        isApplyingEdit = false
        cancelScrub()
        arrowHolding = false
        jklIndex = 0
        ProxyMediaManager.removeProxy(at: proxyURL)
        proxyURL = nil
        removeActiveAudioPreview()
        removeStereoEditingFile()
        standaloneMix = nil
        standaloneMixProcessor = nil
        frameWindowIndex = nil
        basePlaybackAsset = nil
        mediaSource = nil
        editTimeline = nil
        editedFrameTimestamps = []
        projectSourceSegments = []
        placementSourceSegments = []
        mediaDuration = .zero
        originalMediaDuration = .zero
        editPointInput = nil
        inMarker = nil
        outMarker = nil
        playsInOutRange = false
        exportStatus = nil
        exportErrorMessage = nil
        mediaOpenErrorMessage = nil
        mediaStatus = "Inspecting media"
        mediaFilename = url.lastPathComponent
        mediaProgress = nil
        mediaPreparationOutcome = .completed
        isLoadingMedia = true
        player.replaceCurrentItem(with: nil)
        hasMedia = false
        hasVideo = false
        displayTimecode = "00:00:00.000"
        currentTime = 0; currentFrame = 0; frameRate = 0; duration = 0
        minFrameDuration = .invalid
        accessibilityTimecodeLabel = AppPreferences.spokenTimecode(seconds: 0, frameRate: 30)
        announcedImportProgress = 0
        let operationID = UUID()
        silenceEditGeneration = UUID()
        loadID = operationID
        loadTask = Task { @MainActor in
            var preparedProxyURL: URL?
            var pendingStereoFile: URL?
            defer { if let pendingStereoFile { try? FileManager.default.removeItem(at: pendingStereoFile) } }
            do {
                var source: MediaSource
                if let preparedSource {
                    source = preparedSource
                } else {
                    source = try await self.prepareMediaSource(url: url)
                }
                preparedProxyURL = preparedSource == nil && source.usesProxy ? source.playbackURL : nil
                if audioOnly { source = try await source.audioEditingSource() }
                try Task.checkCancellation()
                guard self.loadID == operationID else {
                    throw CancellationError()
                }
                self.mediaProgress = nil
                self.mediaStatus = "Preparing playback"
                self.hasSpatialAudio = try await SpatialAudioPlan.detect(in: source.originalAsset)
                var editingAsset = self.hasSpatialAudio ? source.originalAsset : source.playbackAsset
                self.mediaSource = source
                self.hasVideo = source.hasVideo
                self.proxyURL = preparedSource == nil && source.usesProxy ? source.playbackURL : nil
                preparedProxyURL = nil
                if let track = try await source.playbackAsset.loadTracks(withMediaType: .video).first {
                    self.frameRate = try await track.load(.nominalFrameRate)
                    self.minFrameDuration = try await track.load(.minFrameDuration)
                }
                let loadedDuration = try await source.playbackAsset.load(.duration)
                try Task.checkCancellation()
                let mix = source.hasAudio && !source.hasVideo ? initialStandaloneMix?.normalized : nil
                if mix != nil {
                    let stereo = try await StandaloneClipMix.stereoAsset(editingAsset) { [weak self] progress in
                        guard self?.loadID == operationID else { return }
                        self?.mediaProgress = progress
                    }
                    editingAsset = stereo.asset
                    pendingStereoFile = stereo.file
                }
                let sourceFrameTimestamps = source.frameTimestamps
                self.mediaProgress = nil
                self.mediaStatus = "Preparing playback"
                self.mediaSource = MediaSource(originalURL: source.originalURL, playbackURL: source.playbackURL,
                    originalAsset: source.originalAsset, playbackAsset: source.playbackAsset, contentType: source.contentType,
                    mode: source.mode, frameTimestamps: sourceFrameTimestamps, hasVideo: source.hasVideo, hasAudio: source.hasAudio)
                let requestedRanges = sourceSegments?.map(\.sourceRange.cmTimeRange)
                    .filter { $0.isValid && $0.duration > .zero } ?? []
                let timeline = requestedRanges.isEmpty
                    ? ClipEditTimeline(sourceDuration: loadedDuration)
                    : ClipEditTimeline(sourceRanges: requestedRanges)
                if restoringClipFile {
                    let end = ProjectTime(loadedDuration)
                    guard sourceSegments?.contains(where: { !$0.sourceRange.isValid || $0.sourceRange.end > end }) != true,
                          [initialInMarker, initialOutMarker].compactMap({ $0 }).allSatisfy({ $0 >= .zero && $0 <= ProjectTime(timeline.duration) }) else {
                        throw MediaSourceError.unreadable(relinkingOriginalFilename.map {
                            MediaRelinking.mismatch(selected: url.lastPathComponent, original: $0,
                                reason: "The selected file does not contain the time range required by the saved clip.")
                        } ?? "The saved clip extends beyond this media. Relink the original file.")
                    }
                }
                let playbackAsset: AVAsset
                if requestedRanges.isEmpty && source.hasVideo {
                    playbackAsset = editingAsset
                } else {
                    playbackAsset = try await EditedCompositionBuilder.playbackAsset(
                        asset: editingAsset,
                        sourceRanges: timeline.sourceRanges, includeVideo: source.hasVideo
                    )
                }
                try Task.checkCancellation()
                guard self.loadID == operationID else { throw CancellationError() }
                let item = try self.makePlaybackItem(for: playbackAsset, mix: mix)
                self.standaloneMix = mix
                self.stereoEditingAsset = mix == nil ? nil : editingAsset
                self.stereoEditingFile = pendingStereoFile
                pendingStereoFile = nil
                self.frameWindowIndex = source.hasVideo ? FrameWindowIndex(asset: editingAsset, duration: timeline.duration, sourceRanges: timeline.sourceRanges) : nil
                self.basePlaybackAsset = playbackAsset
                self.player.replaceCurrentItem(with: item)
                self.mediaDuration = timeline.duration
                self.originalMediaDuration = loadedDuration
                self.duration = CMTimeGetSeconds(timeline.duration)
                self.editTimeline = timeline
                self.projectSourceSegments = timeline.sourceRanges.map {
                    SourceSegment(sourceRange: ProjectTimeRange($0))
                }
                self.inMarker = initialInMarker?.cmTime
                self.outMarker = initialOutMarker?.cmTime
                self.refreshPlacementSourceSegments()
                self.editedFrameTimestamps = EditedCompositionBuilder.editedFrameTimestamps(
                    sourceTimestamps: sourceFrameTimestamps,
                    sourceRanges: timeline.sourceRanges
                )
                if let position = initialPosition, position > .zero {
					let target = min(position.cmTime, timeline.duration)
					let finished = await self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
					try Task.checkCancellation()
					guard self.loadID == operationID, self.player.currentItem === item else { throw CancellationError() }
					guard finished else { throw MediaSourceError.unreadable("Couldn’t move to the selected frame. Reopen the clip.") }
					self.updateStoppedPlayhead()
				}
				self.hasMedia = true
                self.mediaProgress = nil
                self.mediaStatus = source.usesProxy && !self.hasSpatialAudio ? "Ready using a playback proxy" : "Ready"
                if source.hasAudio && !source.hasVideo {
                    self.prepareWaveform(asset: source.playbackAsset)
                }
                self.isLoadingMedia = false
                self.loadID = nil
                self.loadTask = nil
                // Complete preparation from the load operation itself, even when
                // SwiftUI coalesces its intermediate loading-state updates.
                loaded?()
            } catch is CancellationError {
                ProxyMediaManager.removeProxy(at: preparedProxyURL)
                guard self.loadID == operationID else { return }
                self.isLoadingMedia = false
                self.mediaProgress = nil
                self.mediaPreparationOutcome = .cancelled
                self.loadID = nil
                self.loadTask = nil
            } catch {
                ProxyMediaManager.removeProxy(at: preparedProxyURL)
                guard self.loadID == operationID else { return }
                self.isLoadingMedia = false
                self.mediaProgress = nil
                self.mediaStatus = "Open failed: \(error.localizedDescription)"
                self.mediaOpenErrorMessage = error.localizedDescription
                self.mediaPreparationOutcome = .failed
                self.loadID = nil
                self.loadTask = nil
            }
        }
    }

    func cancelMediaLoad() {
        guard isLoadingMedia else { return }
        waveformID = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        isPreparingWaveform = false
        loadID = nil
        loadTask?.cancel()
        loadTask = nil
        isLoadingMedia = false
        mediaProgress = nil
        mediaStatus = "Import canceled"
        mediaPreparationOutcome = .cancelled
    }

    func closeMedia() {
		captions.useProjectCaptions([])
		captions.remove()
        editPointInput = nil
        originalMediaDuration = .zero
        silenceEditGeneration = UUID()
        waitingForClipPreview = false
        pendingShuttle = nil
        preparePlayback = nil
        pendingPlaybackStart = nil
        loadID = nil
        loadTask?.cancel()
        loadTask = nil
        waveformID = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        editTask?.cancel()
        editTask = nil
        editID = nil
        isApplyingEdit = false
        exportTask?.cancel()
        isLoadingMedia = false
        mediaProgress = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        removeStereoEditingFile()
        standaloneMix = nil
        standaloneMixProcessor = nil
        ProxyMediaManager.removeProxy(at: proxyURL)
        proxyURL = nil
        removeActiveAudioPreview()
        frameWindowIndex = nil
        basePlaybackAsset = nil
        mediaSource = nil
        editTimeline = nil
        editedFrameTimestamps = []
        projectSourceSegments = []
        placementSourceSegments = []
        sourceWaveform = nil
        waveformSamples = []
        isPreparingWaveform = false
        hasMedia = false
        hasVideo = false
    }

    func applyFilteredPreview(at url: URL, audio: Bool) async throws {
        let asset = AVURLAsset(url: url)
        guard try await asset.loadTracks(withMediaType: audio ? .audio : .video).first != nil else {
            throw AudioPreviewPlaybackError.unavailable
        }
        try Task.checkCancellation()
        installFilteredPreview(asset: asset, url: url, audio: audio)
    }

    /// Called synchronously after the coordinator verifies the prepared request is current.
    func installFilteredPreview(asset: AVAsset, url: URL, audio: Bool) {
        filteredPreviewIsAudio = audio
        replacePlaybackAsset(asset, previewURL: url)
    }

    func applyAudioPreview(at url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard try await asset.loadTracks(withMediaType: .audio).first != nil else {
            throw AudioPreviewPlaybackError.unavailable
        }
        replacePlaybackAsset(asset, previewURL: url)
    }

    func restoreUnprocessedAudioPreview() {
        filteredPreviewIsAudio = nil
        guard let basePlaybackAsset else { return }
        replacePlaybackAsset(basePlaybackAsset, previewURL: nil)
    }

    func togglePlayPause() {
        cancelScrub()
        if waitingForClipPreview { waitingForClipPreview = false; pendingShuttle = nil; return }
        if player.rate != 0 || pendingPlaybackStart != nil {
            pendingPlaybackStart = nil
            jklIndex = 0
            player.currentItem?.cancelPendingSeeks()
            player.pause()
            synchronizePlaybackState()
            return
        }
        pendingShuttle = nil
        if preparePlayback?() == false { waitingForClipPreview = true; return }
        guard let item = player.currentItem else { return }
        let range = markedPlaybackRange
        let start = max(0, range?.start.seconds ?? 0)
        let end = min(duration, range?.end.seconds ?? duration)
        guard end > start else { return }
        updatePlaybackBounds()
        jklIndex = 1
        let position = player.currentTime().seconds
        if Self.shouldRestartPlayback(position: position, end: end) || position < start {
            let request = UUID()
            pendingPlaybackStart = request
            player.seek(to: CMTime(seconds: start, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
                guard let self, self.pendingPlaybackStart == request else { return }
                self.pendingPlaybackStart = nil
                guard finished, self.player.currentItem === item, self.jklIndex == 1 else { return }
                self.player.rate = 1
            }
        } else { player.rate = 1 }
    }

    nonisolated static func shouldRestartPlayback(position: Double, end: Double) -> Bool {
        position.isFinite && end.isFinite && end > 0 && position >= end - 0.002
    }

    func stepForward() { stepForward(frames: 1) }

    func stepForward(frames: Int) {
        guard hasMedia, !arrowHolding else { return }
        cancelScrub(preservingFrameStepPosition: true)
        isSteppingFrames = true
        jklIndex = 0
        player.pause()
        seekFrames(forward: true, count: frames) { [weak self] target in
            self?.scheduleScrubAudio(returningTo: target)
        }
    }

    func stepBackward() { stepBackward(frames: 1) }

    func stepBackward(frames: Int) {
        guard hasMedia, !arrowHolding else { return }
        cancelScrub(preservingFrameStepPosition: true)
        isSteppingFrames = true
        jklIndex = 0
        player.pause()
        seekFrames(forward: false, count: frames) { [weak self] target in
            self?.scheduleScrubAudio(returningTo: target)
        }
    }

    func seekForward()  { cancelScrub(); seekTo(seconds: min(currentTime + 10, duration)) }
    func seekBackward() { cancelScrub(); seekTo(seconds: max(currentTime - 10, 0)) }

    func seek(to fraction: Double) {
        guard duration > 0 else { return }
        cancelScrub()
        seekTo(seconds: fraction * duration)
    }

    func prepareJumpToTime() -> JumpToTimeInput {
        cancelScrub()
        pendingPlaybackStart = nil
        jklIndex = 0
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        updateStoppedPlayhead()
        return JumpToTimeInput(position: max(0, effectivePlayheadTime.seconds), duration: duration,
            frameRate: effectiveFeedbackFrameRate, frames: AppPreferences.timecodeStyle == .frames,
            milliseconds: AppPreferences.showMilliseconds())
    }

    func jump(to seconds: Double, completion: @escaping (Bool) -> Void) {
        guard hasMedia, seconds.isFinite, seconds >= 0, seconds <= duration,
              let item = player.currentItem else { completion(false); return }
        cancelScrub()
        pendingPlaybackStart = nil
        jklIndex = 0
        player.pause()
        updatePlaybackBounds(respectingMarkers: false)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: ProjectTime.defaultTimescale),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            Task { @MainActor in
                guard let self, let item, finished, self.player.currentItem === item else {
                    completion(false); return
                }
                self.updateStoppedPlayhead()
                completion(true)
            }
        }
    }

    func markIn() {
        guard hasMedia, NSApp.modalWindow == nil else { return }
        navigationRequest = nil
        synchronizePlaybackState()
        let time = effectivePlayheadTime
        setInMarker(at: time)
        Logger(subsystem: "com.marconius.trimato", category: "Clip markers").debug("Mark In applied at \(time.seconds, privacy: .public)")
        announce("In marked at \(spokenTime(time))")
    }

    func markOut() {
        guard hasMedia, NSApp.modalWindow == nil else { return }
        navigationRequest = nil
        synchronizePlaybackState()
        let time = effectivePlayheadTime
        setOutMarker(at: time)
        Logger(subsystem: "com.marconius.trimato", category: "Clip markers").debug("Mark Out applied at \(time.seconds, privacy: .public)")
        announce("Out marked at \(spokenTime(time))")
    }

    func setInMarker(at time: CMTime) {
        inMarker = time
        updatePlaybackBounds()
        refreshPlacementSourceSegments()
    }

    func setOutMarker(at time: CMTime) {
        outMarker = time
        updatePlaybackBounds()
        refreshPlacementSourceSegments()
    }

    func updatePlaybackBounds(respectingMarkers: Bool = true) {
        if playsInOutRange && !canPlayInOutRange { playsInOutRange = false }
        let range = respectingMarkers ? markedPlaybackRange : nil
        player.currentItem?.forwardPlaybackEndTime = range?.end ?? .invalid
        player.currentItem?.reversePlaybackEndTime = range?.start ?? .invalid
    }

    func clearIn() {
        let hadMarker = inMarker != nil
        inMarker = nil
        updatePlaybackBounds()
        guard hadMarker else { return }
        refreshPlacementSourceSegments()
        announce("In marker cleared")
    }

    func clearOut() {
        let hadMarker = outMarker != nil
        outMarker = nil
        updatePlaybackBounds()
        guard hadMarker else { return }
        refreshPlacementSourceSegments()
        announce("Out marker cleared")
    }

    var silenceTrimFrameRate: Double { hasVideo ? Double(frameRate) : 0 }

    var canTrimSilences: Bool {
        hasMedia && mediaSource?.hasAudio == true && !isLoadingMedia && !isApplyingEdit && !isExporting
    }

    func silenceTrimInput(markedOnly: Bool) throws -> (URL, ClipEditTimeline, CMTimeRange, AVAsset) {
        guard canTrimSilences, let mediaSource, let editTimeline else { throw SilenceTrimError.noAudio }
        let range: CMTimeRange
        if markedOnly {
            guard let marked = Self.validExportRange(inMarker: inMarker, outMarker: outMarker) else {
                throw ClipEditError.invalidSelection
            }
            range = marked
        } else { range = CMTimeRange(start: .zero, duration: editTimeline.duration) }
        return (mediaSource.originalURL, editTimeline, range,
                stereoEditingAsset ?? (hasSpatialAudio ? mediaSource.originalAsset : mediaSource.playbackAsset))
    }

    private struct ClipEditSnapshot {
        let timeline: ClipEditTimeline
        let asset: AVAsset
        let inMarker: CMTime?
        let outMarker: CMTime?
        let time: CMTime
        let sourceURL: URL
        let generation: UUID
    }

    func applySilenceTrim(_ plan: SilenceTrimPlan, previewAsset: AVAsset,
                          expectedTimeline: ClipEditTimeline, undoManager: UndoManager?) throws {
        guard let undoManager else { throw SilenceTrimError.undoUnavailable }
        guard canTrimSilences, editTimeline == expectedTimeline, let source = mediaSource else {
            throw SilenceTrimError.changedClip
        }
        restoreClipEdit(ClipEditSnapshot(timeline: ClipEditTimeline(sourceRanges: plan.sourceRanges),
            asset: previewAsset, inMarker: inMarker.map(plan.remap), outMarker: outMarker.map(plan.remap),
            time: inMarker.map(plan.remap) ?? .zero, sourceURL: source.originalURL, generation: silenceEditGeneration),
            undoManager: undoManager)
    }

    private func restoreClipEdit(_ snapshot: ClipEditSnapshot, undoManager: UndoManager?, actionName: String = "Trim Silences") {
        guard let source = mediaSource, source.originalURL == snapshot.sourceURL,
              silenceEditGeneration == snapshot.generation,
              let current = editTimeline, let basePlaybackAsset else {
            UndoAnnouncements.shared.skipConfirmation(for: undoManager)
            return
        }
        let previous = ClipEditSnapshot(timeline: current, asset: basePlaybackAsset,
            inMarker: inMarker, outMarker: outMarker, time: effectivePlayheadTime, sourceURL: source.originalURL, generation: silenceEditGeneration)
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] target in
            guard target.editTimeline == snapshot.timeline else {
                UndoAnnouncements.shared.skipConfirmation(for: undoManager)
                return
            }
            target.restoreClipEdit(previous, undoManager: undoManager, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
        player.pause(); cancelScrub()
        editTimeline = snapshot.timeline
        projectSourceSegments = snapshot.timeline.sourceRanges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
        editedFrameTimestamps = EditedCompositionBuilder.editedFrameTimestamps(
            sourceTimestamps: source.frameTimestamps, sourceRanges: snapshot.timeline.sourceRanges)
        mediaDuration = snapshot.timeline.duration
        duration = mediaDuration.seconds
        inMarker = snapshot.inMarker; outMarker = snapshot.outMarker
        refreshPlacementSourceSegments(); refreshWaveformSamples()
        removeActiveAudioPreview()
        frameWindowIndex = hasVideo ? FrameWindowIndex(asset: hasSpatialAudio ? source.originalAsset : source.playbackAsset, duration: snapshot.timeline.duration, sourceRanges: snapshot.timeline.sourceRanges) : nil
        self.basePlaybackAsset = snapshot.asset
        installPlaybackItem(for: snapshot.asset)
        frameStepPosition = snapshot.time
        updatePlaybackBounds(respectingMarkers: false)
        player.seek(to: snapshot.time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = snapshot.time.seconds
        currentFrame = JumpToTimeInput.frameNumber(seconds: currentTime, rate: effectiveFeedbackFrameRate)
        displayTimecode = Self.formatTimecode(snapshot.time)
        refreshAccessibilityTimecode()
        if undoManager?.isUndoing != true { announce("Clip edit updated") }
    }

    func deleteSelection() {
        guard let range = Self.validExportRange(inMarker: inMarker, outMarker: outMarker) else {
            announce("Set an In marker earlier than the Out marker before deleting")
            return
        }
        applyDeletion(
            range,
            targetTime: range.start,
            actionDescription: "Selection deleted"
        )
    }

    func trimStartToPlayhead() {
        let playhead = effectivePlayheadTime
        guard CMTimeCompare(playhead, .zero) > 0 else {
            announce("The playhead is already at the start")
            return
        }
        applyDeletion(
            CMTimeRange(start: .zero, end: playhead),
            targetTime: .zero,
            actionDescription: "Start trimmed to playhead"
        )
    }

    func trimEndFromPlayhead() {
        let playhead = effectivePlayheadTime
        guard CMTimeCompare(playhead, mediaDuration) < 0 else {
            announce("The playhead is already at the end")
            return
        }
        applyDeletion(
            CMTimeRange(start: playhead, end: mediaDuration),
            targetTime: playhead,
            actionDescription: "End trimmed from playhead"
        )
    }

    func goToStart() {
        jump(to: .init(kind: .start, time: .zero))
    }

    func goToEnd() {
        guard mediaDuration.isValid, mediaDuration > .zero else { return }
        jump(to: .init(kind: .end, time: mediaDuration))
    }

    func goToPreviousTimelinePoint() {
        guard let point = Self.timelineDestination(
            from: effectivePlayheadTime,
            movingForward: false,
            duration: mediaDuration,
            inMarker: inMarker,
            outMarker: outMarker,
            sourceRanges: editTimeline?.sourceRanges ?? [], captions: visibleCaptions
        ) else { return }
        jump(to: point)
    }

    func goToNextTimelinePoint() {
        guard let point = Self.timelineDestination(
            from: effectivePlayheadTime,
            movingForward: true,
            duration: mediaDuration,
            inMarker: inMarker,
            outMarker: outMarker,
            sourceRanges: editTimeline?.sourceRanges ?? [], captions: visibleCaptions
        ) else { return }
        jump(to: point)
    }

    @discardableResult
    func prepareEditPoint(undoManager: UndoManager? = nil) -> Bool {
        guard hasMedia, !isLoadingMedia, !isApplyingEdit, !isExporting, editPointInput == nil,
              let timeline = editTimeline,
              let point = timeline.editPoints.first(where: {
                  abs(CMTimeSubtract($0.time, effectivePlayheadTime).seconds) < 1 / Double(ProjectTime.defaultTimescale)
              }) else { return false }
        player.pause(); cancelScrub()
        frameStepPosition = point.time
        editPointUndoManager = undoManager
        editPointInput = ClipEditPointInput(generation: silenceEditGeneration, timeline: timeline, point: point,
            sourceDuration: originalMediaDuration, frameRate: effectiveFeedbackFrameRate, frames: showingFrames)
        return true
    }

    func applyEditPoint(_ input: ClipEditPointInput, timeline: ClipEditTimeline, undoManager: UndoManager?) async throws {
        guard let undoManager = editPointUndoManager ?? undoManager else {
            throw QuitDraftError(message: "The edit point could not be adjusted. Close this sheet and reopen the Cutting Board.")
        }
        guard !isApplyingEdit, !isExporting, let source = mediaSource,
              silenceEditGeneration == input.generation, editTimeline == input.timeline else {
            throw QuitDraftError(message: "The clip has changed. Close this sheet and reopen the edit point.")
        }
        // Revalidate the adjacent source ranges before preparing or changing playback.
        guard let point = timeline.editPoints.first(where: { $0.index == input.point.index }),
              let verified = try? input.timeline.adjustingEditPoint(input.point.index, inTime: point.inTime, outTime: point.outTime),
              verified == timeline else {
            throw QuitDraftError(message: "The edit point could not be adjusted. Check the In and Out values.")
        }
        guard timeline != input.timeline else { return }
        let operationID = UUID()
        editID = operationID
        isApplyingEdit = true
        defer {
            if editID == operationID { isApplyingEdit = false; editID = nil }
        }
        let asset = try await EditedCompositionBuilder.playbackAsset(
            asset: stereoEditingAsset ?? (hasSpatialAudio ? source.originalAsset : source.playbackAsset),
            sourceRanges: timeline.sourceRanges, includeVideo: hasVideo)
        try Task.checkCancellation()
        guard silenceEditGeneration == input.generation, editTimeline == input.timeline else {
            throw QuitDraftError(message: "The clip has changed. Close this sheet and reopen the edit point.")
        }
        restoreClipEdit(ClipEditSnapshot(timeline: timeline, asset: asset, inMarker: nil, outMarker: nil,
            time: point.time, sourceURL: source.originalURL, generation: input.generation),
            undoManager: undoManager, actionName: "Adjust \(input.point.name)")
    }

    @Published var clipEffectsReady = true
    private var pendingShuttle: Int?
    @Published var waitingForClipPreview = false
    var preparePlayback: (() -> Bool)?

    func completePreviewPreparation(ready: Bool) {
        clipEffectsReady = ready
        if ready && waitingForClipPreview {
            waitingForClipPreview = false
            if let speed = pendingShuttle {
                pendingShuttle = nil
                jklIndex = speed
                applyJKLRate()
            } else {
                togglePlayPause()
            }
        }
    }
    var clipExportBaseName: String? {
        mediaSource.map { $0.originalURL.deletingPathExtension().lastPathComponent + "-trimmed" }
    }

    func clipExportInput(source: MediaSource, timeline: ClipEditTimeline, range: CMTimeRange?) -> (source: MediaSource, ranges: [CMTimeRange]) {
        guard let url = activeAudioPreviewURL else { return (source, timeline.sourceRanges(in: range)) }
        let rendered = MediaSource.native(url: url, asset: AVURLAsset(url: url), contentType: .quickTimeMovie,
            mode: .nativePlaybackMP4Export, hasVideo: filteredPreviewIsAudio == false,
            hasAudio: filteredPreviewIsAudio == true || source.hasAudio)
        return (rendered, [range ?? CMTimeRange(start: .zero, duration: timeline.duration)])
    }

	private func exportProjectContext(_ window: NSWindow) -> ProjectController? {
		guard let context = ClipEditorCommandRouter.shared.activeContext, context.hostWindow === window else { return nil }
		return context.controller
	}

    func exportTrimmedClip() {
        guard preparePlayback?() != false, clipEffectsReady else { announce("Wait for a valid clip preview before exporting"); return }
        guard NSApp.modalWindow == nil, !isExporting, !isPresentingExportPanel, !isApplyingEdit else { return }
        guard var mediaSource, let editTimeline, let baseName = clipExportBaseName else {
            announce("Open a media file before exporting")
            return
        }

        let editedExportRange: CMTimeRange?
        if inMarker == nil, outMarker == nil {
            editedExportRange = nil
        } else if let selection = Self.validExportRange(inMarker: inMarker, outMarker: outMarker) {
            editedExportRange = selection
        } else {
            announce("Set both In and Out, with In earlier than Out, or clear both markers")
            return
        }
		let originalURL = mediaSource.originalURL
		let input = clipExportInput(source: mediaSource, timeline: editTimeline, range: editedExportRange)
        mediaSource = input.source
        let sourceRanges = input.ranges
        guard !sourceRanges.isEmpty else {
            announce("Choose a section that contains audio or video, then export again")
            return
        }

        let mixedAudio: (asset: AVAsset, mix: StandaloneClipMix, range: CMTimeRange)?
        if let standaloneMix, let asset = player.currentItem?.asset {
            let range = editedExportRange ?? CMTimeRange(start: .zero, duration: editTimeline.duration)
            mixedAudio = (asset, standaloneMix, range)
        } else {
            mixedAudio = nil
        }
        var formats = ExportFormat.projectFormats.filter { format in
            (format.isAudioOnly && mediaSource.hasAudio) || (!format.isAudioOnly && mediaSource.hasVideo)
        }
        if (mixedAudio == nil || mixedAudio?.mix == .neutral), mediaSource.mode == .nativePassthrough,
           let sourceContentType = mediaSource.contentType,
           ClipExporter.canPassthrough(asset: mediaSource.originalAsset, sourceContentType: sourceContentType) {
            formats.insert(.original, at: 0)
        }
        guard let parentWindow = NSApp.keyWindow ?? NSApp.mainWindow else { return }
		isPresentingExportPanel = true
		Task { @MainActor [weak self] in
			guard let self else { return }
			var picture: VideoExportContext?
			if mediaSource.hasVideo {
				picture = await VideoExportContext.inspect(mediaSource.originalAsset, url: mediaSource.originalURL,
					duration: sourceRanges.reduce(0) { $0 + $1.duration.seconds },
					ffmpeg: mediaSource.mode != .nativePassthrough && !self.hasSpatialAudio)
				picture?.preserveHDR = AppPreferences.preserveHDR()
				picture?.spatialBitRate = await VideoExportContext.audioRate(mediaSource.originalAsset, rendered: false)
				if sourceRanges.count == 1 {
					picture?.estimateAsset = mediaSource.originalAsset
					picture?.start = sourceRanges[0].start
				}
			}
			var context: AudioExportContext?
			let audioURL = mixedAudio == nil ? mediaSource.originalURL : originalURL
			if mediaSource.hasAudio, var source = await AudioExportContext.inspect(audioURL) {
				if let mixedAudio, mixedAudio.mix != .neutral {
					source = .init(sampleRate: source.sampleRate, channels: 2)
				}
				let ffmpeg = mediaSource.mode != .nativePassthrough && mixedAudio == nil && !self.hasSpatialAudio
				let hdr = picture?.hdr == true
				context = AudioExportContext(duration: mixedAudio?.range.duration.seconds ?? sourceRanges.reduce(0) { $0 + $1.duration.seconds },
					source: source, ffmpeg: ffmpeg, mixed: mixedAudio != nil,
					hdr: hdr && AppPreferences.preserveHDR(), nativeVideo: ffmpeg && hdr)
			}
			guard self.mediaSource?.originalURL == originalURL, parentWindow.isVisible else {
				self.isPresentingExportPanel = false
				return
			}
			self.isPresentingExportPanel = false
			let owner = self.exportProjectContext(parentWindow)
			let exportCues = CaptionFileCodec.cues(self.visibleCaptions, within: editedExportRange.map(ProjectTimeRange.init))
			let session = ExporterSession(.clip, origin: parentWindow, name: baseName,
				projectURL: owner?.projectSaveCoordinator?.projectURL, bookmark: owner?.project.recordingsFolderBookmark,
				urls: [UUID(): originalURL, UUID(): mediaSource.originalURL], formats: formats, audio: context, video: picture,
				spatial: self.hasSpatialAudio && mixedAudio == nil, clipCaptions: exportCues)
			session.originalExtension = mediaSource.originalURL.pathExtension
			if let owner { session.additionalSources = Array(owner.resolvedMediaURLs().values) }
			if let url = self.captions.file { session.additionalSources.append(url) }
			session.context = .clip
			session.clip = { selection, progress in
				let format = selection.format
				let outputURL = selection.url
				let settings = selection.settings
				let video = selection.video
				let audioMode = selection.audioMode
				if selection.captionDelivery == .burnedIn {
					try await ClipExporter.burnCaptions(exportCues, source: mediaSource.originalURL,
						ranges: sourceRanges, selection: selection, progress: progress)
					return
				}
				if let mixedAudio, format.isAudioOnly {
					try await mixedAudio.mix.exportAudio(asset: mixedAudio.asset, range: mixedAudio.range,
														format: format, to: outputURL, settings: settings, progress: progress)
					return
				}
				switch mediaSource.mode {
				case .nativePassthrough:
					try await ClipExporter.export(
						asset: mediaSource.originalAsset, sourceRanges: sourceRanges,
						sourceContentType: mediaSource.contentType, format: format,
						to: outputURL, preserveSpatialAudio: audioMode == .preserveSpatial, settings: settings, video: video, progress: progress
					)
				case .nativePlaybackMP4Export, .proxyPlaybackMP4Export:
					try await FFmpegClipExporter.export(
						sourceURL: mediaSource.originalURL, sourceRanges: sourceRanges,
						hasAudio: mediaSource.hasAudio, format: format,
						to: outputURL, audioMode: audioMode, settings: settings, video: video, progress: progress
					)
				}
			}
			self.presentExporter(session, source: originalURL, timeline: editTimeline)
		}
	}

	private func presentExporter(_ session: ExporterSession, source: URL, timeline: ClipEditTimeline) {
		let start = inMarker
		let end = outMarker
		let preview = activeAudioPreviewURL
		let mix = standaloneMix
		let revision = captions.revision
		session.valid = { [weak self] in
			guard let self else { return false }
			return self.captions.revision == revision && self.mediaSource?.originalURL == source && self.editTimeline == timeline &&
				self.inMarker == start && self.outMarker == end && self.standaloneMix == mix && self.activeAudioPreviewURL == preview
		}
		session.available = { [weak self] in self?.isExporting == false }
		session.running = { [weak self] task in
			self?.isExporting = task != nil
			self?.exportTask = task
		}
		session.present()
	}

    func exportWaveformImage() {
        guard canExportWaveform, NSApp.modalWindow == nil,
              let window = NSApp.keyWindow, window.attachedSheet == nil,
              let mediaSource, let editTimeline else { return }
        let mix = standaloneMix
        let ranges: [CMTimeRange]
        let asset: AVAsset
        if mix != nil {
            guard preparePlayback?() != false, let playback = player.currentItem?.asset else { return }
            ranges = [Self.validExportRange(inMarker: inMarker, outMarker: outMarker)
                      ?? CMTimeRange(start: .zero, duration: editTimeline.duration)]
            asset = playback
        } else {
            ranges = WaveformImageExporter.sourceRanges(in: editTimeline, inMarker: inMarker, outMarker: outMarker)
            asset = mediaSource.usesProxy ? mediaSource.playbackAsset : mediaSource.originalAsset
        }
        let baseName = mediaSource.originalURL.deletingPathExtension().lastPathComponent + "-waveform"
		let owner = exportProjectContext(window)
		let session = ExporterSession(.waveform, origin: window, name: baseName,
			projectURL: owner?.projectSaveCoordinator?.projectURL, bookmark: owner?.project.recordingsFolderBookmark, urls: [UUID(): mediaSource.originalURL])
		if let owner { session.additionalSources = Array(owner.resolvedMediaURLs().values) }
		session.context = .waveform
		session.waveform = { url, format, options, progress in
			try await WaveformImageExporter.export(asset: asset, sourceRanges: ranges,
				protecting: mediaSource.originalURL, format: format, to: url,
				mix: mix, options: options, progress: progress)
		}
		presentExporter(session, source: mediaSource.originalURL, timeline: editTimeline)
	}

	func runClipExport(
		outputURL: URL,
		status: String,
		progressTitle: String,
		initialProgress: Double?,
		failureTitle: String,
		context: ExportFailure.Context = .clip,
		returnWindow: NSWindow?,
		operation: @escaping (@escaping @MainActor @Sendable (Double) -> Void) async throws -> Void
	) {
		guard !isExporting else { return }
		let presenter = exportProgressPresenter ?? OperationProgressWindowCoordinator.shared
		let cancel: () -> Void = { [weak self] in self?.cancelExport() }
		let progress = OperationProgress(title: progressTitle, progress: initialProgress, cancel: cancel,
			announceCompletion: false, presentsFailureMessage: true)
		exportFailureTitle = ExportFailureTitle(text: failureTitle)
		exportStatus = status
		exportErrorMessage = nil
		isExporting = true
		let sessionID = presenter.present(progress, returnWindow: returnWindow)
		exportTask = Task { @MainActor in
			defer { outputURL.stopAccessingSecurityScopedResource() }
			let outcome: OperationProgressOutcome
			var failureMessage: String?
			do {
				try Task.checkCancellation()
				try await operation { value in
					var update = progress
					update.progress = value
					_ = presenter.update(update, id: sessionID)
				}
				outcome = .completed
			} catch {
				if Task.isCancelled || error is CancellationError {
					outcome = .cancelled
				} else {
					outcome = .failed
					failureMessage = ExportFailure.message(error, context: context)
				}
			}
			exportTask = nil
			presenter.finish(id: sessionID, outcome: outcome) { [weak self] in
				guard let self else { return }
				if outcome == .completed { exportStatus = nil }
				isExporting = false
				switch outcome {
				case .completed:
					let filename = outputURL.lastPathComponent
					if let exportCompletionFeedback {
						exportCompletionFeedback(filename)
					} else {
						InterfaceSounds.shared.exportCompleted()
						ExportNotificationCenter.postExportCompleted(filename: filename)
					}
					announce("Export complete")
				case .cancelled:
					exportStatus = "Export canceled"
				case .failed:
					exportStatus = nil
					exportErrorMessage = failureMessage
				}
			}
		}
	}

	func cancelExport() {
		guard let exportTask else { return }
		exportTask.cancel()
		exportStatus = "Canceling export"
		announce("Canceling export")
	}

    func dismissExportError() {
        exportErrorMessage = nil
    }

    func reportMediaOpenFailure(_ error: Error) {
        isLoadingMedia = false
        mediaProgress = nil
        mediaStatus = "Open failed: \(error.localizedDescription)"
        mediaOpenErrorMessage = error.localizedDescription
        announce("Open failed. \(error.localizedDescription)")
    }

    func dismissMediaOpenError() {
        mediaOpenErrorMessage = nil
    }

    static func validExportRange(inMarker: CMTime?, outMarker: CMTime?) -> CMTimeRange? {
        guard let inMarker, let outMarker,
              inMarker.isValid, outMarker.isValid,
              CMTimeCompare(inMarker, outMarker) < 0 else { return nil }
        return CMTimeRange(start: inMarker, end: outMarker)
    }

    static func trimmedFilename(for sourceURL: URL) -> String {
        trimmedFilename(for: sourceURL, convertingToMP4: false)
    }

    static func trimmedFilename(for sourceURL: URL, convertingToMP4: Bool) -> String {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let fileExtension = convertingToMP4 ? "mp4" : sourceURL.pathExtension
        return fileExtension.isEmpty
            ? "\(baseName)-trimmed"
            : "\(baseName)-trimmed.\(fileExtension)"
    }

    static func orderedTimelinePoints(
        duration: CMTime,
        inMarker: CMTime?,
        outMarker: CMTime?,
        sourceRanges: [CMTimeRange] = [], captions: [CaptionCue] = []
    ) -> [TimelinePoint] {
        guard duration.isValid, CMTimeCompare(duration, .zero) > 0 else { return [] }
        var points = [TimelinePoint(kind: .start, time: .zero)]
        if let inMarker, inMarker.isValid {
            points.append(.init(kind: .inMarker, time: inMarker))
        }
        if let outMarker, outMarker.isValid {
            points.append(.init(kind: .outMarker, time: outMarker))
        }
        for point in ClipEditTimeline(sourceRanges: sourceRanges).editPoints {
            if CMTimeCompare(point.time, .zero) > 0, CMTimeCompare(point.time, duration) < 0 {
                points.append(.init(kind: .edit, time: point.time, editNumber: point.index + 1))
            }
        }
        for cue in captions where cue.start.cmTime < duration {
			points.append(.init(kind: .caption, time: cue.start.cmTime, caption: cue.text))
		}
		points.append(.init(kind: .end, time: duration))
        points.sort {
            let comparison = CMTimeCompare($0.time, $1.time)
            return comparison == 0 ? $0.kind.rawValue < $1.kind.rawValue : comparison < 0
        }

        return points.reduce(into: []) { result, point in
            if let last = result.last, CMTimeCompare(last.time, point.time) == 0 {
                if let text = point.caption {
					result[result.count - 1].caption = [last.caption, text].compactMap { $0 }.joined(separator: ", ")
				}
				if let number = point.editNumber { result[result.count - 1].editNumber = number }
                return
            }
            result.append(point)
        }
    }

    static func timelineDestination(
        from currentTime: CMTime,
        movingForward: Bool,
        duration: CMTime,
        inMarker: CMTime?,
        outMarker: CMTime?,
        sourceRanges: [CMTimeRange] = [], captions: [CaptionCue] = []
    ) -> TimelinePoint? {
        let points = orderedTimelinePoints(
            duration: duration,
            inMarker: inMarker,
            outMarker: outMarker,
            sourceRanges: sourceRanges, captions: captions
        )
        if movingForward {
            return points.first { CMTimeCompare($0.time, currentTime) > 0 }
        }
        return points.last { CMTimeCompare($0.time, currentTime) < 0 }
    }

    // MARK: - JKL

    func pressJ() {
        cancelScrub()
        jklIndex = jklIndex > 0 ? -1 : max(jklIndex - 1, -jklSpeeds.count)
        applyJKLRate()
    }

    func pressK() {
        togglePlayPause()
    }

    func pressL() {
        cancelScrub()
        jklIndex = jklIndex < 0 ? 1 : min(jklIndex + 1, jklSpeeds.count)
        applyJKLRate()
    }

    // MARK: - Private: arrow key held / released

    private func arrowHeld(forward: Bool) {
        if !arrowHolding {
            guard preparePlayback?() != false else { return }
            arrowHolding = true
            cancelScrub()
            jklIndex = forward ? 1 : -1
        }
        let rate: Float = forward ? 1.0 : -1.0
        updatePlaybackBounds(respectingMarkers: false)
        if player.rate != rate { player.rate = rate }
    }

    private func arrowKeyUp() {
        guard arrowHolding else { return }
        arrowHolding = false
        cancelScrub()
        jklIndex = 0
        player.pause()
    }

    // MARK: - Private: frame seeking

    // Seeks forward or backward by the requested number of frames using the track's minFrameDuration
    // (or a computed fallback) and calls the completion handler once the seek has landed.
    // Audio preview starts only after the selected video frame is ready.
    private func seekFrames(forward: Bool, count: Int, completion: @escaping (CMTime) -> Void) {
        let count = max(count, 1)
        if !editedFrameTimestamps.isEmpty {
            let timestamps = editedFrameTimestamps
            let current = frameStepPosition ?? player.currentTime()
            let target: CMTime
            if forward {
                if let first = FrameTimestampSearch.firstAfter(current, in: timestamps),
                   first + count - 1 < timestamps.count {
                    target = timestamps[first + count - 1]
                } else { target = mediaDuration }
            } else {
                if let last = FrameTimestampSearch.lastBefore(current, in: timestamps),
                   last - count + 1 >= 0 {
                    target = timestamps[last - count + 1]
                } else { target = .zero }
            }
            frameStepPosition = target
            frameSeeker.seek(player, to: target) { completion(target) }
            return
        }

        if let index = frameWindowIndex, hasVideo {
            queuedFrameSteps.append((forward, count, completion))
            guard frameWindowTask == nil else { return }
            let requestID = UUID()
            frameWindowRequest = requestID
            frameWindowTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.frameWindowRequest == requestID { self.frameWindowTask = nil } }
                do {
                    while !self.queuedFrameSteps.isEmpty {
                        let request = self.queuedFrameSteps.removeFirst()
                        let current = self.frameStepPosition ?? self.player.currentTime()
                        let target = try await index.target(from: current, forward: request.0, count: request.1)
                        try Task.checkCancellation()
                        self.frameStepPosition = target
                        self.frameSeeker.seek(self.player, to: target) { request.2(target) }
                    }
                } catch is CancellationError { }
                catch {
                    guard self.frameWindowRequest == requestID else { return }
                    self.queuedFrameSteps.removeAll()
                    self.finishFrameStepping()
                    self.mediaOpenErrorMessage = "Frame navigation failed. Close and reopen the clip. \(error.localizedDescription)"
                }
            }
            return
        }

        let frameDur: CMTime
        if minFrameDuration.isValid, minFrameDuration.value > 0 {
            frameDur = minFrameDuration
        } else if frameRate > 0 {
            frameDur = CMTime(value: 1, timescale: CMTimeScale(frameRate.rounded()))
        } else {
            frameDur = CMTime(value: 1, timescale: 30)
        }

        let current = frameStepPosition ?? player.currentTime()
        let jumpDuration = CMTimeMultiply(frameDur, multiplier: Int32(count))
        let unclampedTarget: CMTime = forward
            ? CMTimeAdd(current, jumpDuration)
            : CMTimeSubtract(current, jumpDuration)
        let nonnegativeTarget = CMTimeMaximum(unclampedTarget, .zero)
        let target = mediaDuration.isValid && mediaDuration > .zero
            ? CMTimeMinimum(nonnegativeTarget, mediaDuration)
            : nonnegativeTarget
        frameStepPosition = target

        frameSeeker.seek(player, to: target) { completion(target) }
    }

    // MARK: - Private: audio scrub

    private func scheduleScrubAudio(returningTo target: CMTime) {
        guard frameStepPosition == target, let item = player.currentItem else { return }
        let standaloneMix = self.standaloneMix
        if hasSpatialAudio && standaloneMix == nil { schedulePlayerScrubAudio(returningTo: target); return }
        isScrubbing = true
        scrubTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Each reader needs its own tap state while the player owns the live tap.
                let scrubMix = try await standaloneMix?.audioMix(for: item.asset) ?? item.audioMix
                let samples = try await FrameAudioSamples.read(asset: item.asset, mix: scrubMix, at: target)
                try Task.checkCancellation()
                guard self.frameStepPosition == target, self.player.currentItem === item else { return }
                try self.frameAudioPreview.play(samples, volume: self.player.volume, muted: self.player.isMuted)
                self.isScrubbing = false
                self.finishFrameStepping()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.frameStepPosition == target, self.player.currentItem === item else { return }
                self.schedulePlayerScrubAudio(returningTo: target)
            }
        }
    }

    private func schedulePlayerScrubAudio(returningTo target: CMTime) {
        guard frameStepPosition == target else { return }
        isScrubbing = true
        updatePlaybackBounds(respectingMarkers: false)
        player.play()
        scrubTask = Task { [weak self] in
            guard let self else { return }
            let end = min(target.seconds + 0.2, self.duration)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while self.player.currentTime().seconds < end, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard !Task.isCancelled, self.isScrubbing, self.frameStepPosition == target else { return }
            }
            guard !Task.isCancelled, self.isScrubbing, self.frameStepPosition == target else { return }
            self.isScrubbing = false
            self.player.pause()
            await self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.frameStepPosition == target else { return }
            self.finishFrameStepping()
        }
    }

    private func finishFrameStepping() {
        isSteppingFrames = false
        updateStoppedPlayhead()
    }

    private func cancelScrub(preservingFrameStepPosition: Bool = false) {
        navigationRequest = nil
        frameAudioPreview.stop()
        frameSeeker.cancel()
        scrubTask?.cancel()
        scrubTask = nil
        if isScrubbing { isScrubbing = false; player.pause() }
        if !preservingFrameStepPosition {
            frameWindowRequest = UUID()
            frameWindowTask?.cancel()
            frameWindowTask = nil
            queuedFrameSteps.removeAll()
            frameStepPosition = nil
            isSteppingFrames = false
        }
    }

    private func seekTo(seconds: Double, completion: (() -> Void)? = nil) {
        seekTo(time: CMTime(seconds: seconds, preferredTimescale: 600), completion: completion)
    }

    private func seekTo(time: CMTime, completion: (() -> Void)? = nil) {
        let item = player.currentItem
        player.seek(to: time,
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                self.updateStoppedPlayhead()
                completion?()
            }
        }
    }

    private func applyJKLRate() {
        guard preparePlayback?() != false else {
            pendingShuttle = jklIndex
            waitingForClipPreview = true
            return
        }
        updatePlaybackBounds()
        guard jklIndex != 0 else { player.pause(); return }
        let speed = jklSpeeds[min(abs(jklIndex) - 1, jklSpeeds.count - 1)]
        player.rate = jklIndex > 0 ? speed : -speed
    }

    private func replacePlaybackAsset(_ asset: AVAsset, previewURL: URL?) {
        let position = player.currentTime()
        let rate = player.rate
        let previousPreviewURL = activeAudioPreviewURL
        player.pause()
        guard installPlaybackItem(for: asset) else { return }
        activeAudioPreviewURL = previewURL
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished, rate != 0 else { return }
            self?.player.rate = rate
        }
        if previousPreviewURL != previewURL, let previousPreviewURL {
            try? FileManager.default.removeItem(at: previousPreviewURL)
        }
    }

    private func removeActiveAudioPreview() {
        if let activeAudioPreviewURL {
            try? FileManager.default.removeItem(at: activeAudioPreviewURL)
        }
        activeAudioPreviewURL = nil
    }

    private func removeStereoEditingFile() {
        if let stereoEditingFile { try? FileManager.default.removeItem(at: stereoEditingFile) }
        stereoEditingFile = nil
        stereoEditingAsset = nil
    }

    private func makePlaybackItem(for asset: AVAsset, mix: StandaloneClipMix?) throws -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        guard let mix else { return item }
        guard let track = asset.tracks(withMediaType: .audio).first else { throw AudioPreviewPlaybackError.unavailable }
        let processor = TrackMixProcessor(trackID: UUID(), matrix: mix.matrix)
        item.audioMix = try StandaloneClipMix.makeAudioMix(track: track, processor: processor)
        standaloneMixProcessor = processor
        return item
    }

    @discardableResult
    private func installPlaybackItem(for asset: AVAsset) -> Bool {
        do {
            let item = try makePlaybackItem(for: asset, mix: standaloneMix)
            player.replaceCurrentItem(with: item)
            return true
        } catch {
            announce("The audio mix could not be applied. \(error.localizedDescription)")
            return false
        }
    }

    private func applyDeletion(
        _ range: CMTimeRange,
        targetTime: CMTime,
        actionDescription: String
    ) {
        guard hasMedia, !isExporting, !isApplyingEdit,
              let mediaSource, var updatedTimeline = editTimeline else { return }
        do {
            try updatedTimeline.delete(editedRange: range)
        } catch {
            announce(error.localizedDescription)
            return
        }

        player.pause()
        cancelScrub()
        isApplyingEdit = true
        announce("Applying edit")
        let operationID = UUID()
        editID = operationID
        editTask = Task { @MainActor in
            do {
                let composition = try await EditedCompositionBuilder.playbackAsset(
                    asset: self.stereoEditingAsset ?? (self.hasSpatialAudio ? mediaSource.originalAsset : mediaSource.playbackAsset),
                    sourceRanges: updatedTimeline.sourceRanges, includeVideo: mediaSource.hasVideo
                )
                try Task.checkCancellation()
                guard self.editID == operationID else { return }

                self.editTimeline = updatedTimeline
                self.projectSourceSegments = updatedTimeline.sourceRanges.map {
                    SourceSegment(sourceRange: ProjectTimeRange($0))
                }
                self.editedFrameTimestamps = EditedCompositionBuilder.editedFrameTimestamps(
                    sourceTimestamps: mediaSource.frameTimestamps,
                    sourceRanges: updatedTimeline.sourceRanges
                )
                self.mediaDuration = updatedTimeline.duration
                self.duration = CMTimeGetSeconds(updatedTimeline.duration)
                self.inMarker = nil
                self.outMarker = nil
                self.refreshPlacementSourceSegments()
                self.refreshWaveformSamples()
                self.removeActiveAudioPreview()
                self.frameWindowIndex = mediaSource.hasVideo ? FrameWindowIndex(asset: self.hasSpatialAudio ? mediaSource.originalAsset : mediaSource.playbackAsset, duration: updatedTimeline.duration, sourceRanges: updatedTimeline.sourceRanges) : nil
                self.basePlaybackAsset = composition
                self.installPlaybackItem(for: composition)
                let destination = CMTimeMinimum(targetTime, updatedTimeline.duration)
                await self.player.seek(to: destination, toleranceBefore: .zero, toleranceAfter: .zero)
                self.currentTime = max(CMTimeGetSeconds(destination), 0)
                self.currentFrame = JumpToTimeInput.frameNumber(seconds: self.currentTime, rate: self.effectiveFeedbackFrameRate)
                self.displayTimecode = Self.formatTimecode(destination)
                self.accessibilityTimecodeLabel = self.buildAccessibilityLabel()
                self.isApplyingEdit = false
                self.editID = nil
                self.editTask = nil
                self.announce(actionDescription)
            } catch is CancellationError {
                guard self.editID == operationID else { return }
                self.isApplyingEdit = false
                self.editID = nil
                self.editTask = nil
            } catch {
                guard self.editID == operationID else { return }
                self.isApplyingEdit = false
                self.editID = nil
                self.editTask = nil
                self.announce("Edit failed. \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Private: markers and navigation

    private var effectivePlayheadTime: CMTime {
        frameStepPosition ?? player.currentTime()
    }

    private func jump(to point: TimelinePoint) {
        guard hasMedia else { return }
        cancelScrub()
        pendingPlaybackStart = nil
        jklIndex = 0
        player.pause()
        updatePlaybackBounds(respectingMarkers: false)
        // Keep the exact target for the next navigation command, including while a seek is pending.
        frameStepPosition = point.time
        let request = UUID()
        navigationRequest = request
        seekTo(time: point.time) { [weak self] in
            guard let self, self.navigationRequest == request else { return }
            self.navigationRequest = nil
            self.announce(AppPreferences.timecodeFeedback == .whenStopped
                ? "\(point.spokenName), \(self.spokenTime(point.time))" : point.spokenName)
        }
    }

    func spokenTime(_ time: CMTime) -> String {
        if AppPreferences.timecodeStyle == .frames {
            return "Frame \(JumpToTimeInput.frameNumber(seconds: time.seconds, rate: effectiveFeedbackFrameRate))"
        }
        return AppPreferences.spokenTimecode(seconds: time.seconds, frameRate: effectiveFeedbackFrameRate)
    }

    private func announce(_ message: String) {
        guard !AudioCaptureSession.suppressesAnnouncements else { return }
        if let announcementHandler { announcementHandler(message); return }
        let element: Any = NSApp.keyWindow?.contentView ?? NSApp!
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    // MARK: - Private: observers & key monitor

    private func updateDisplayedTime(_ time: CMTime) {
        displayTimecode = Self.formatTimecode(time)
        let seconds = CMTimeGetSeconds(time)
        currentTime = seconds.isFinite ? max(seconds, 0) : 0
        currentFrame = JumpToTimeInput.frameNumber(seconds: currentTime, rate: effectiveFeedbackFrameRate)
    }

    private func updateStoppedPlayhead() {
        guard player.rate == 0, !isScrubbing, !isSteppingFrames else { return }
        updateDisplayedTime(effectivePlayheadTime)
        refreshAccessibilityTimecode()
    }

    private func setupTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            guard let self else { return }
            if self.player.rate == 0, !self.isScrubbing, !self.isSteppingFrames {
                self.updateStoppedPlayhead()
            } else {
                self.updateDisplayedTime(time)
            }
        }
    }

    private func synchronizePlaybackState() {
        // Queued KVO values can be stale after another command. Read the player now.
        let rate = player.rate
        playbackClock.updateMotion(isPlayheadMoving)
        if isPlaying != (rate != 0) { isPlaying = rate != 0 }
        if playbackRate != rate { playbackRate = rate }
        if rate == 0 { updateStoppedPlayhead() }
    }

    private func setupRateObserver() {
        rateObserver = player.publisher(for: \.rate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.synchronizePlaybackState() }
    }

    private func setupKeyEventMonitor() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyEvent(event)
        }
    }

    // Shared with silent regression checks so they exercise the actual keyboard route.
    func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
		if NumericValueSlider.owns(event) { return event }
        guard !self.isLoadingMedia, !self.isExporting, !self.isApplyingEdit,
              self.hasMedia, NSApp.modalWindow == nil,
              event.window?.sheetParent == nil, event.window?.attachedSheet == nil,
              self.keyboardCommandsAreActive?() != false else {
            return event
        }

        if effectControlFocused, [49, 51, 117, 125, 126].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { return event }

        if let editor = event.window?.firstResponder as? NSTextView, editor.isEditable { return event }
        let commandSet: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let commandModifiers = event.modifierFlags.intersection(commandSet)
        let unmodified = event.modifierFlags.intersection([.command, .control, .option]).isEmpty

        switch event.type {
        case .keyDown:
            if commandModifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76,
               event.window?.firstResponder is NativePlayheadSlider.PlayheadSlider {
                if event.isARepeat { return event }
                if prepareEditPoint(undoManager: event.window?.undoManager) { return nil }
            }
            if commandModifiers == .option, isActiveCuttingBoard {
                // Option modifies the characters themselves on some keyboard layouts.
                let character = event.characters(byApplyingModifiers: [])?.lowercased()
                if character == "i" || character == "o" {
                    if !event.isARepeat {
                        if character == "i" { self.clearIn() } else { self.clearOut() }
                    }
                    return nil
                }
            }
            if commandModifiers == .command {
                if event.charactersIgnoringModifiers == "[" {
                    if !event.isARepeat { self.trimStartToPlayhead() }
                    return nil
                }
                if event.charactersIgnoringModifiers == "]" {
                    if !event.isARepeat { self.trimEndFromPlayhead() }
                    return nil
                }
                if event.charactersIgnoringModifiers?.lowercased() == "e" {
                    if !event.isARepeat {
                        DispatchQueue.main.async { [weak self] in
                            self?.exportTrimmedClip()
                        }
                    }
                    return nil
                }
                if event.charactersIgnoringModifiers?.lowercased() == "r",
                   let createProjectFromClipAction = self.createProjectFromClipAction {
                    if !event.isARepeat {
                        DispatchQueue.main.async {
                            createProjectFromClipAction()
                        }
                    }
                    return nil
                }
                switch event.keyCode {
                case 123: // Command+Left arrow
                    if !event.isARepeat { self.goToPreviousTimelinePoint() }
                    return nil
                case 124: // Command+Right arrow
                    if !event.isARepeat { self.goToNextTimelinePoint() }
                    return nil
                case 126: // Command+Up arrow
                    if !event.isARepeat { self.goToStart() }
                    return nil
                case 125: // Command+Down arrow
                    if !event.isARepeat { self.goToEnd() }
                    return nil
                default:
                    break
                }
            }

            if commandModifiers == .shift, event.keyCode == 123 || event.keyCode == 124 {
                guard !ClipEditorKeyboardRouting.focusedControlReservesArrowKeys() else { return event }
                if event.keyCode == 123 { self.stepBackward(frames: 10) }
                else { self.stepForward(frames: 10) }
                return nil
            }
            if commandModifiers.isEmpty, event.keyCode == 115 || event.keyCode == 119 {
                if !event.isARepeat {
                    if event.keyCode == 115 { self.goToStart() }
                    else { self.goToEnd() }
                }
                return nil
            }
            switch event.keyCode {
            case 51, 117: // Delete and Forward Delete
                guard unmodified else { return event }
                if !event.isARepeat { self.deleteSelection() }
                return nil
            case 49: // Space: toggle, ignore repeat
                guard unmodified else { return event }
                guard !ClipEditorKeyboardRouting.focusedControlReservesSpace(in: event.window) else {
                    return event
                }
                if !event.isARepeat { self.togglePlayPause() }
                return nil
            case 123: // Left arrow
                guard unmodified else { return event }
                guard !ClipEditorKeyboardRouting.focusedControlReservesArrowKeys() else { return event }
                if event.isARepeat { self.arrowHeld(forward: false) }
                else               { self.stepBackward() }
                return nil
            case 124: // Right arrow
                guard unmodified else { return event }
                guard !ClipEditorKeyboardRouting.focusedControlReservesArrowKeys() else { return event }
                if event.isARepeat { self.arrowHeld(forward: true) }
                else               { self.stepForward() }
                return nil
            default: break
            }
            // Letter shortcuts ignore key repeat.
            if !event.isARepeat, unmodified {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case ";" where commandModifiers.isEmpty: self.goToPreviousTimelinePoint(); return nil
                case "'" where commandModifiers.isEmpty: self.goToNextTimelinePoint(); return nil
                case "t":
                    self.announceCurrentTimecodeOnDemand()
                    return nil
                case "i": self.markIn(); return nil
                case "o": self.markOut(); return nil
                case "j": self.pressJ(); return nil
                case "k": self.pressK(); return nil
                case "l": self.pressL(); return nil
                default: return event
                }
            }
            return event

        case .keyUp:
            switch event.keyCode {
            case 123, 124:
                guard !ClipEditorKeyboardRouting.focusedControlReservesArrowKeys() else { return event }
                self.arrowKeyUp()
                return nil
            default: return event
            }

        default:
            return event
        }
    }

    private func refreshPlacementSourceSegments() {
        guard let editTimeline else {
            placementSourceSegments = []
            return
        }
        let selectedRanges: [CMTimeRange]
        if inMarker == nil, outMarker == nil {
            selectedRanges = editTimeline.sourceRanges
        } else if let range = Self.validExportRange(inMarker: inMarker, outMarker: outMarker) {
            selectedRanges = editTimeline.sourceRanges(in: range)
        } else {
            selectedRanges = []
        }
        placementSourceSegments = selectedRanges.map {
            SourceSegment(sourceRange: ProjectTimeRange($0))
        }
    }

    private var waveformID = UUID()

    func refreshWaveformPreference() {
        let enabled = AppPreferences.showAudioWaveforms(in: waveformPreferences)
        guard showsAudioWaveforms != enabled else { return }
        showsAudioWaveforms = enabled
        waveformID = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        isPreparingWaveform = false
        sourceWaveform = nil
        waveformSamples = []
        if enabled, hasMedia, !hasVideo, let asset = mediaSource?.playbackAsset {
            prepareWaveform(asset: asset)
        }
    }

    private func prepareWaveform(asset: AVAsset) {
        guard showsAudioWaveforms else { return }
        let requestID = UUID()
        waveformID = requestID
        waveformTask?.cancel()
        sourceWaveform = nil
        waveformSamples = []
        isPreparingWaveform = true
        waveformTask = Task { @MainActor [weak self] in
            do {
                let waveform = try await AudioWaveformAnalyzer.analyze(asset: asset)
                try Task.checkCancellation()
                guard let self, self.waveformID == requestID, self.showsAudioWaveforms else { return }
                self.sourceWaveform = waveform
                self.refreshWaveformSamples()
                self.isPreparingWaveform = false
                self.waveformTask = nil
            } catch {
                guard self?.waveformID == requestID else { return }
                self?.isPreparingWaveform = false
                self?.waveformTask = nil
            }
        }
    }

    private func refreshWaveformSamples() {
        guard let sourceWaveform, let editTimeline else {
            waveformSamples = []
            return
        }
        waveformSamples = sourceWaveform.samples(for: editTimeline.sourceRanges)
    }

    // MARK: - Private: media preparation

    private func prepareMediaSource(url: URL) async throws -> MediaSource {
        let asset = AVURLAsset(url: url)
        let contentType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        let isProtected = (try? await asset.load(.hasProtectedContent)) ?? false
        if isProtected { throw MediaSourceError.protectedContent }
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        let hasNativeVideo = ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false
        let hasNativeAudio = ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false

        if isPlayable, let contentType,
           ClipExporter.canPassthrough(asset: asset, sourceContentType: contentType) {
            let timestamps: [CMTime] = []
            return .native(
                url: url,
                asset: asset,
                contentType: contentType,
                mode: .nativePassthrough,
                frameTimestamps: timestamps,
                hasVideo: hasNativeVideo,
                hasAudio: hasNativeAudio
            )
        }

        if isPlayable, !hasNativeVideo, hasNativeAudio {
            return .native(
                url: url,
                asset: asset,
                contentType: contentType,
                mode: .nativePlaybackMP4Export,
                hasVideo: false,
                hasAudio: true
            )
        }

        updateImportStatus("Analyzing media compatibility")
        let report = try await FFmpegMediaProbe.inspect(url: url)
        try FFmpegMediaProbe.validateForMP4Conversion(report)
        let timestamps: [CMTime] = []

        if isPlayable {
            return .native(
                url: url,
                asset: asset,
                contentType: contentType,
                mode: .nativePlaybackMP4Export,
                frameTimestamps: timestamps,
                hasVideo: report.videoStream != nil,
                hasAudio: report.hasAudio
            )
        }

        updateImportStatus("Creating playback proxy")
        announcedImportProgress = 0
        mediaProgress = 0
        let generatedProxy = try await ProxyMediaManager.createProxy(
            sourceURL: url,
            duration: report.duration,
            hasVideo: report.videoStream != nil
        ) { [weak self] progress in
            self?.updateImportProgress(progress)
        }
        do {
            try Task.checkCancellation()
            let proxyAsset = AVURLAsset(url: generatedProxy)
            return MediaSource(
                originalURL: url,
                playbackURL: generatedProxy,
                originalAsset: asset,
                playbackAsset: proxyAsset,
            contentType: contentType,
                mode: .proxyPlaybackMP4Export,
                frameTimestamps: timestamps,
                hasVideo: report.videoStream != nil,
                hasAudio: report.hasAudio
            )
        } catch {
            ProxyMediaManager.removeProxy(at: generatedProxy)
            throw error
        }
    }

    private func updateImportStatus(_ status: String) {
        mediaStatus = status
    }

    private func beginFrameIndexing() {
        announcedImportProgress = 0
        mediaProgress = 0
        updateImportStatus("Indexing frames")
    }

    private func updateFrameIndexProgress(_ progress: Double) {
        if progress == 0 { beginFrameIndexing() }
        mediaProgress = progress
    }

    private func updateImportProgress(_ progress: Double) {
        mediaProgress = progress
    }

    static func importProgressMilestone(for progress: Double) -> Int {
        let clamped = min(max(progress, 0), 1)
        return Int(clamped * 100) / 25 * 25
    }

    // MARK: - Private: accessibility & timecode formatting

    func refreshTimecodePreference() {
        let next = TimecodePresentationPreference()
        guard next != timecodePreference else { return }
        timecodePreference = next
        showingFrames = next.style == .frames
        objectWillChange.send()
        accessibilityTimecodeLabel = buildAccessibilityLabel()
    }

    private func buildAccessibilityLabel() -> String {
        spokenTime(CMTime(seconds: currentTime, preferredTimescale: ProjectTime.defaultTimescale))
    }

    private var effectiveFeedbackFrameRate: Double {
        ProjectFormat.stableFrameRate(frameRate > 0 ? Double(frameRate) : 30)
    }

    private func refreshAccessibilityTimecode() {
        guard player.rate == 0, !isScrubbing, !isSteppingFrames else { return }
        let value = buildAccessibilityLabel()
        guard accessibilityTimecodeLabel != value else { return }
        accessibilityTimecodeLabel = value
    }

    func refreshAccessibilityValueForFocus() {
        updateStoppedPlayhead()
    }

    private func announceCurrentTimecodeOnDemand() {
        announce(AppPreferences.spokenTimecode(
            seconds: max(CMTimeGetSeconds(effectivePlayheadTime), 0),
            frameRate: effectiveFeedbackFrameRate
        ))
    }

    static func formatTimecode(_ time: CMTime) -> String {
        guard time.isValid, !time.isIndefinite else { return "00:00:00.000" }
        let totalSeconds = CMTimeGetSeconds(time)
        guard totalSeconds.isFinite, totalSeconds >= 0 else { return "00:00:00.000" }
        let totalMs = Int((totalSeconds * 1000).rounded(.towardZero))
        let ms = totalMs % 1000
        let totalSec = totalMs / 1000
        return String(format: "%02d:%02d:%02d.%03d",
                      totalSec / 3600, (totalSec / 60) % 60, totalSec % 60, ms)
    }
}

/// Only the changing playback display observes this clock. Playback controls and
/// the surrounding editor must not rebuild for every AVPlayer time callback.
@MainActor final class ClipPlaybackClock: ObservableObject {
    @Published private(set) var isMoving = false

    func updateMotion(_ moving: Bool) {
        if isMoving != moving { isMoving = moving }
    }

    @Published var time = 0.0
    @Published var frame = 0
    @Published var timecode = "00:00:00.000"
}
