import AVFoundation
import Combine
import SwiftUI

@MainActor
final class TrackEffectsSession: ObservableObject, Identifiable {
    let id = UUID()
    let controller: ProjectController
    let scope: CuttingBoardScope
	let captions = ClipCaptionSession()
    @Published private(set) var track: TimelineTrack
    @Published private(set) var baseline: TrimatoProject
    @Published private(set) var filters: [ClipFilter]
    @Published private(set) var changedKinds: Set<ClipFilterKind> = []

	let initialTime: ProjectTime
    let selectedIDs: Set<UUID>?
    var title: String { selectedIDs == nil ? "Track Cutting Board" : "Clips Cutting Board" }

    private static func displayedFilters(track: TimelineTrack, ids: Set<UUID>?) -> [ClipFilter] {
        guard let ids else { return track.effectDefaults }
        let clips = track.sortedClips.filter { ids.contains($0.id) }
        // An effect with different settings can be applied to the group through Add Effect.
        return clips.first?.filters.filter { filter in
            clips.dropFirst().allSatisfy { clip in
                clip.filters.contains { other in
                    var copy = other
                    copy.id = filter.id
                    return copy == filter
                }
            }
        } ?? []
    }

    init(controller: ProjectController, track: TimelineTrack, selectedIDs: Set<UUID>? = nil) {
        initialTime = controller.timelinePlayhead
        self.selectedIDs = selectedIDs
        self.controller = controller
        self.track = track
        self.scope = selectedIDs.map { .selectedClips(trackID: track.id, clipIDs: $0) } ?? .track(track.id)
        self.baseline = controller.project
        self.filters = Self.displayedFilters(track: track, ids: selectedIDs)
    }

    // A confirmed effect edit is a single project undo transaction.
    func commit(_ filter: ClipFilter) throws {
        let project = controller.project
        guard let current = project.track(id: track.id) else { throw TrackEffectsError.projectChanged }
        var filters = Self.displayedFilters(track: current, ids: selectedIDs)
        if let index = filters.firstIndex(where: { $0.kind == filter.kind }) { filters[index] = filter }
        else { filters.append(filter) }
        try controller.applyTrackEffects(trackID: track.id, filters: filters,
                                         applying: [filter.kind], expectedProject: project, selectedIDs: selectedIDs,
                                         actionName: selectedIDs == nil ? "Apply Track Effects" : "Apply Clip Effects")
        refresh()
    }

    func commitRemoval(_ filter: ClipFilter) throws {
        let project = controller.project
        guard let current = project.track(id: track.id) else { throw TrackEffectsError.projectChanged }
        try controller.applyTrackEffects(trackID: track.id,
            filters: Self.displayedFilters(track: current, ids: selectedIDs).filter { $0.kind != filter.kind },
            applying: [filter.kind], expectedProject: project, selectedIDs: selectedIDs, actionName: "Remove \(filter.kind.title)")
        refresh()
    }

    func refresh() {
        guard let current = controller.project.track(id: track.id) else { return }
        let project = controller.project
        if track != current { track = current }
        let displayed = Self.displayedFilters(track: current, ids: selectedIDs)
        if filters != displayed { filters = displayed }
        changedKinds = []
        if baseline != project { baseline = project }
    }

    var hasChanges: Bool { !changedKinds.isEmpty }

    func set(_ filter: ClipFilter) {
        if let index = filters.firstIndex(where: { $0.kind == filter.kind }) { filters[index] = filter }
        else { filters.append(filter) }
        changedKinds.insert(filter.kind)
    }

    func remove(_ filter: ClipFilter) {
        filters.removeAll { $0.id == filter.id }
        changedKinds.insert(filter.kind)
    }

    func reapplyAll() { changedKinds.formUnion(filters.map(\.kind)) }

	func previewTime(_ time: ProjectTime, in project: TrimatoProject) -> ProjectTime {
		guard selectedIDs != nil else { return min(time, project.duration) }
		for part in project.track(id: track.id)?.sortedClips ?? [] {
			guard let clip = baseline.timelineClip(id: part.id),
				clip.visibleTimelineStart <= time, time <= clip.timelineEnd else { continue }
			return part.visibleTimelineStart + (time - clip.visibleTimelineStart)
		}
		return .zero
	}

	func previewCaptions(in project: TrimatoProject) -> [CaptionCue] {
		let parts = project.track(id: track.id)?.sortedClips ?? []
		var cues = [CaptionCue]()
		var last = [UUID: Int]()
		for part in parts {
			guard let clip = baseline.timelineClip(id: part.id) else { continue }
			for var cue in baseline.cuttingBoardCaptions(for: clip, preview: part) {
				let original = cue.id
				if let i = last[original] {
					if cues[i].end == cue.start {
						cues[i].end = cue.end
						continue
					}
					cue.id = UUID()
				}
				last[original] = cues.count
				cues.append(cue)
			}
		}
		return cues.sorted { $0.start < $1.start }
	}

    func previewProject() throws -> TrimatoProject {
        var draft = baseline
        try draft.setTrackEffects(trackID: track.id, filters: filters, applying: changedKinds, selectedIDs: selectedIDs)
        if let selectedIDs { return try ClipsCuttingBoard(project: draft, trackID: track.id, ids: selectedIDs).preview() }
        return try draft.cuttingBoardPreview(trackID: track.id)
    }

    func registerQuitDraft(close: @escaping () -> Void) {
        controller.quitEdits.register(id, entry: .init(priority: 100, hasChanges: { self.hasChanges }, validate: {
            guard self.controller.project == self.baseline else { throw TrackEffectsError.projectChanged }
        }, apply: { try self.apply(); close() }))
    }

    func unregisterQuitDraft() { controller.quitEdits.remove(id) }

    func apply() throws {
        try controller.applyTrackEffects(trackID: track.id, filters: filters,
                                         applying: changedKinds, expectedProject: baseline, selectedIDs: selectedIDs)
    }
}

struct TrackCuttingBoardView: View {
    @ObservedObject var session: TrackEffectsSession
    @ObservedObject var player: ProjectPlayerViewModel
    private typealias EffectFocus = BoardEffectFocus<UUID>
    @FocusState private var effectKeyboardFocus: EffectFocus?
    @AccessibilityFocusState private var effectVoiceOverFocus: EffectFocus?
    @State private var returnEffectFocus: EffectFocus = .add
    @State private var removing: ClipFilter?
    @State private var editing: ClipFilter?
    private struct EffectAddition: Identifiable {
        var id: UUID { filter.id }
        let filter: ClipFilter
        let kinds: [ClipFilterKind]
    }

    @State private var adding: EffectAddition?
    // Hand off the result without refreshing the presenting window while the sheet closes.
    private final class AdditionResult {
        var draft: EffectAddition?
    }
    @State private var additionResult = AdditionResult()
    @State private var boardProject: TrimatoProject?
	@State private var captionSecond = 0
    @State private var trimmingSilences = false
    @State private var jumpInput: JumpToTimeInput?
    @State private var error: ApplicationMessageDescriptor?
    @AppStorage(AppPreferenceKey.showAudioWaveforms) private var showAudioWaveforms = false
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
	private enum PreviewTarget: Hashable { case videoFrame }
	@AccessibilityFocusState(for: .voiceOver) private var previewFocus: PreviewTarget?
	@StateObject private var entryFocus = ClipEditorEntryFocus()
    @State private var waveformSamples: [Float] = []
    @State private var waveformLoading = false

    private var available: [ClipFilterKind] {
        ClipFilterKind.allCases.filter { $0.isAudio == (session.track.kind == .audio) && !session.filters.map(\.kind).contains($0) }
    }

    private var boardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            CuttingBoardLayout(heading: session.selectedIDs == nil ? "\(session.track.name) — Track Cutting Board" : session.title, compact: true) {
                previewArea
            } controls: {
                playbackArea
            }
            markerControls.padding(.horizontal, 20)
            VStack(alignment: .leading, spacing: 12) {
                if player.isPreparing {
                    ProgressView(session.selectedIDs == nil ? "Preparing Track" : "Preparing Clips", value: player.preparationProgress ?? 0)
                    Button("Cancel Preparation") { player.cancelPreparation() }
                }
                if let message = player.errorMessage {
                    Text(message).textSelection(.enabled)
                    Button("Retry Preview", action: preparePreview)
                } else if player.preparationWasCancelled {
                    Button("Prepare Preview", action: preparePreview)
                }
                if session.track.kind == .audio || (session.selectedIDs != nil && boardProject?.tracks.contains(where: { $0.kind == .audio && !$0.clips.isEmpty }) == true) {
                    Button("Trim Silences…") { player.stopMixerPlayback(); trimmingSilences = true }
                        .disabled(session.track.clips.isEmpty || player.isPreparing)
                }
                CuttingBoardEffectsView(heading: session.selectedIDs == nil ? "Track Effects" : "Clip Effects", rows: session.filters.map {
                    BoardEffectRow(id: $0.id, title: $0.kind.title, enabled: $0.enabled)
                }, canAdd: !available.isEmpty, keyboard: $effectKeyboardFocus, accessibility: $effectVoiceOverFocus,
                    add: beginAddition, edit: { id in effect(id).map(beginEdit) },
                    toggle: { id in effect(id).map(toggle) }, remove: { id in effect(id).map(beginRemoval) })
                HStack {
                    Spacer()
                    ContextualHelpButton(topic: .filters)
                }
            }.padding(.horizontal, 20).padding(.bottom, 12)
        }
    }

    var body: some View {
        ScrollView {
            boardContent.fixedSize(horizontal: false, vertical: true)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 660, idealHeight: 840)
        .focusedObject(player)
		.modifier(ClipCaptionImporter(captions: session.captions, owner: { entryFocus.window }))
        .sheet(item: $jumpInput) { input in
            JumpToTimeView(input: input, cancel: { jumpInput = nil }, seek: player.jump) { jumpInput = nil }
        }
        .modifier(TrimPauseWindow(presented: $trimmingSilences, boardWindow: {
            NSApp.windows.first { ($0.windowController as? TrackCuttingBoardWindowController)?.session === session }
        }) { completed in
            TrackTrimSilencesView(controller: session.controller, trackID: session.track.id,
                markedRange: player.exportRange, selectedIDs: session.selectedIDs, applied: { result in
                    session.captions.trim(result.map)
					player.remapAfterSilenceTrim(result.map)
                    completed(result)
                    session.refresh()
                })
        })
        .sheet(item: $adding, onDismiss: {
            if additionResult.draft == nil { restoreEffectFocus() }
        }) { draft in
            TrackEffectParametersSheet(kinds: draft.kinds, filter: draft.filter, adding: true,
                save: { filter in
                    additionResult.draft = EffectAddition(filter: filter, kinds: draft.kinds)
                }, cancel: { adding = nil }, saveOnQuit: { filter in
                    try session.commit(filter)
                    adding = nil
                })
        }
        // SwiftUI can call onDismiss while the macOS sheet is still attached.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            .receive(on: RunLoop.main)) { notification in
            guard let window = notification.object as? NSWindow,
                  let editor = window.windowController as? TrackCuttingBoardWindowController,
                  editor.session === session, additionResult.draft != nil else { return }
            finishAddition()
        }
        .sheet(item: $editing, onDismiss: restoreEffectFocus) { filter in
            TrackEffectParametersSheet(kinds: [filter.kind], filter: filter, adding: false,
                save: { try session.commit($0); editing = nil }, cancel: { editing = nil },
                remove: { try remove(filter) })
        }
        .sheet(item: $removing, onDismiss: restoreEffectFocus) { filter in
            TrackEffectRemovalSheet(filter: filter, remove: { try remove(filter) }, cancel: { removing = nil })
        }
        .applicationMessage(error) {
            error = nil
            if let draft = additionResult.draft {
                additionResult.draft = nil
                adding = draft
            } else {
                restoreEffectFocus()
            }
        }
        .task {
            // The document's player must not compete with this isolated audition.
            session.controller.projectPlayer?.stopMixerPlayback()
            preparePreview()
        }
        .onChange(of: session.baseline) { preparePreview() }
        .onChange(of: effectKeyboardFocus) {
            player.cuttingBoardEffectControlFocused = effectKeyboardFocus != nil
        }
        .onDisappear {
            player.cuttingBoardEffectControlFocused = false
            player.stopMixerPlayback()
            player.cancelPreparation()
        }
    }

    private struct WaveformRequest: Equatable {
        let item: ObjectIdentifier?
        let enabled: Bool
    }

    private var previewArea: some View {
        ZStack {
            EditorTheme.workspace
            if session.track.kind == .video {
				EditorVideoPreview(player: player.player, captionCues: ClipCaptionSession.preview(player.boardCaptions, second: captionSecond),
					captionDuration: player.duration, captionRenderSize: ClipCaptionSession.previewSize(player.player.currentItem?.presentationSize), accessibleFrame: true,
					frameDescription: player.accessibilityTimecodeLabel,
					frameIdentifier: "trimato.cutting-board.frame", minimumHeight: 120,
					focus: $previewFocus, focusTarget: .videoFrame) { EmptyView() }
					.onReceive(player.playbackClock.$time.map { Int($0.seconds) }.removeDuplicates()) {
						if !player.boardCaptions.isEmpty { captionSecond = $0 }
					}
					.onChange(of: player.boardCaptions) { captionSecond = Int(player.currentTime.seconds) }
            } else if showAudioWaveforms {
                AudioWaveformView(samples: waveformSamples, isLoading: waveformLoading)
            }
        }
        .frame(minWidth: 640, minHeight: 120, maxHeight: 240)
        .overlay(alignment: .bottom) {
            Rectangle().fill(EditorTheme.separator).frame(height: 1).accessibilityHidden(true)
        }
        .task(id: WaveformRequest(item: player.player.currentItem.map(ObjectIdentifier.init), enabled: showAudioWaveforms)) {
            waveformSamples = []
            guard showAudioWaveforms, session.track.kind == .audio,
                  let asset = player.waveformAsset() else { return }
            waveformLoading = true
            defer { waveformLoading = false }
            do {
                let waveform = try await AudioWaveformAnalyzer.analyzeProject(asset: asset, audioMix: nil)
                try Task.checkCancellation()
                waveformSamples = waveform.samples
            } catch { }
        }
    }

    private var markerControls: some View {
        CuttingBoardMarkerControls(inDisplay: player.inMarkerDisplay, outDisplay: player.outMarkerDisplay,
            hasIn: player.inMarker != nil, hasOut: player.outMarker != nil, enabled: player.canControlPlayback,
            identifier: "trimato.track-editor.markers", markIn: player.markIn, markOut: player.markOut,
            clearIn: player.clearIn, clearOut: player.clearOut) { EmptyView() }
    }

	private var openingRequest: ClipEditorEntryRequest {
		ClipEditorEntryRequest(owner: entryFocus,
			ready: player.canControlPlayback && !player.isPreparing && player.errorMessage == nil,
			willEnter: player.refreshAccessibilityValueForFocus, completed: {})
	}

    private var playbackArea: some View {
        VStack(spacing: 10) {
            TrackCuttingBoardPlayhead(player: player, points: player.editPoints,
				markers: boardProject?.track(id: session.track.id)?.markers ?? [], label: session.selectedIDs == nil ? "Track playhead" : "Clips playhead",
				entry: openingRequest)
                .disabled(!player.canControlPlayback)
                .tint(EditorTheme.playhead)
            Button { jumpInput = player.prepareJumpToTime() } label: {
                VStack(spacing: 2) {
                    ProjectLiveTimecode(clock: player.playbackClock, showingFrames: player.showingFrames)
                        .editorFont(.title1, design: .monospaced, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(EditorTheme.accent(for: accentChoice))
                    Text(player.showingFrames ? "Frames" : "Timecode")
                        .editorFont(.caption1, design: .monospaced)
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.selectedIDs == nil ? "Track timecode" : "Clips timecode")
            .accessibilityValue(player.accessibilityTimecodeLabel)
            .disabled(!player.canControlPlayback)
            GroupBox {
                HStack {
                    Button("Go to start", systemImage: "backward.end.fill", action: player.goToStart)
                    Button("Previous edit point", systemImage: "chevron.left.2", action: player.goToPreviousEdit)
                    Button("Next edit point", systemImage: "chevron.right.2", action: player.goToNextEdit)
                    Button("Go to end", systemImage: "forward.end.fill", action: player.goToEnd)
                }
            } label: { Text("Move and Edit").accessibilityHidden(true) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Move and Edit")
            .accessibilityIdentifier("trimato.track-editor.move-and-edit")
            .disabled(!player.canControlPlayback)
            CuttingBoardPlaybackControls(
                enabled: player.canControlPlayback, isPlaying: player.isPlaying,
                waitingForPreview: false, playbackRate: player.playbackRate,
                canPlayRange: player.exportRange != nil && player.canControlPlayback,
                playsRange: Binding(get: { player.playsCuttingBoardRange }, set: player.setPlaysCuttingBoardRange),
                identifier: "trimato.track-editor.playback",
                stepBackward: { player.stepBackward() }, skipBackward: player.seekBackward,
                togglePlayback: {
                    if player.playsCuttingBoardRange { player.togglePlayback() }
                    else { player.toggleMixerPlayback() }
                }, skipForward: player.seekForward,
                stepForward: { player.stepForward() })

        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(EditorTheme.controlSurface)
    }

    private func preparePreview() {
        do {
            let project = try session.previewProject()
			let position = boardProject == nil ? session.previewTime(session.initialTime, in: project) : player.precisePlayhead
            boardProject = project
			session.captions.changed = { [weak player] in player?.setBoardCaptions($0) }
			session.captions.prepareBoard(project.track(id: session.track.id)?.sortedClips ?? [], duration: project.duration)
			session.captions.useProjectCaptions(session.previewCaptions(in: project), boardClock: true)
			player.requestPreparation(project: project, mediaURLs: session.controller.resolvedMediaURLs(), initialTime: position)
            player.selectEditPointTrack(session.track.id, in: project)
        } catch {
            self.error = ApplicationMessageDescriptor(title: session.selectedIDs == nil ? "Track Preview Failed" : "Clips Preview Failed", message: error.localizedDescription)
        }
    }

    @discardableResult
    private func commit(_ filter: ClipFilter) -> Bool {
        do {
            try session.commit(filter)
            return true
        } catch {
            self.error = ApplicationMessageDescriptor(title: "Effect Could Not Be Applied", message: error.localizedDescription)
            return false
        }
    }

    private func beginAddition() {
        let kinds = available
        guard let first = kinds.first else { return }
        returnEffectFocus = .add
        player.stopMixerPlayback()
        adding = EffectAddition(filter: ClipFilter(kind: first), kinds: kinds)
    }

    private func finishAddition() {
        if let draft = additionResult.draft {
            guard commit(draft.filter) else { return }
            additionResult.draft = nil
            if available.isEmpty, let row = session.filters.first(where: { $0.kind == draft.filter.kind }) {
                returnEffectFocus = .effect(row.id)
            }
        }
        restoreEffectFocus()
    }

    private func beginEdit(_ filter: ClipFilter) {
        returnEffectFocus = .effect(filter.id)
        player.stopMixerPlayback()
        editing = filter
    }

    private func beginRemoval(_ filter: ClipFilter) {
        returnEffectFocus = .effect(filter.id)
        player.stopMixerPlayback()
        removing = filter
    }

    private func effect(_ id: UUID) -> ClipFilter? {
        session.filters.first { $0.id == id }
    }

    private func toggle(_ filter: ClipFilter) {
        var updated = filter
        updated.enabled.toggle()
        commit(updated)
    }

    private func restoreEffectFocus() {
        Task { @MainActor in
            await Task.yield()
            effectKeyboardFocus = returnEffectFocus
            effectVoiceOverFocus = returnEffectFocus
        }
    }

    private func remove(_ filter: ClipFilter) throws {
        let index = session.filters.firstIndex(where: { $0.id == filter.id }) ?? 0
        try session.commitRemoval(filter)
        if session.filters.isEmpty { returnEffectFocus = .add }
        else { returnEffectFocus = .effect(session.filters[min(index, session.filters.count - 1)].id) }
        removing = nil
        editing = nil
    }

}

private struct TrackEffectParametersSheet: View {
    @Environment(\.dismiss) private var dismiss
    let kinds: [ClipFilterKind]
    @State var filter: ClipFilter
    let adding: Bool
    let save: (ClipFilter) throws -> Void
    @State private var failure: ApplicationMessageDescriptor?
    let cancel: () -> Void
    var saveOnQuit: ((ClipFilter) throws -> Void)? = nil
    var remove: (() throws -> Void)? = nil
    @State private var confirmingRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(adding ? "Add Effect" : filter.kind.title).font(.title2).accessibilityAddTraits(.isHeader)
            if adding {
                Picker("Effect", selection: Binding(get: { filter.kind }, set: { filter = ClipFilter(kind: $0) })) {
                    ForEach(kinds) { Text($0.title).tag($0) }
                }
            }
            Toggle("Enable Effect", isOn: $filter.enabled)
            ClipFilterParameters(filter: $filter)
            Button("Reset Parameters") {
                let id = filter.id
                let enabled = filter.enabled
                filter = ClipFilter(kind: filter.kind)
                filter.id = id
                filter.enabled = enabled
            }
            if remove != nil {
                Button("Remove…") { confirmingRemoval = true }
            }
            NativeModalActions(helpTopic: .filters, primaryTitle: adding ? "Add" : "Apply", primaryEnabled: true,
                cancel: cancel, primary: {
                    do {
                        try filter.validate()
                        try save(filter)
                        if adding { dismiss() }
                    } catch { failure = ApplicationMessageDescriptor(title: "Effect Could Not Be Applied", message: error.localizedDescription) }
                })
        }
        .padding(EditorTheme.dialogPadding).frame(width: 620)
        .applicationMessage(failure) { failure = nil }
        .sheet(isPresented: $confirmingRemoval) {
            TrackEffectRemovalSheet(filter: filter, remove: {
                try remove?()
                confirmingRemoval = false
            }, cancel: { confirmingRemoval = false })
        }
        .pendingQuitDraft(filter, validate: { try filter.validate() }, apply: { try (saveOnQuit ?? save)(filter) })
    }
}

private struct TrackEffectRemovalSheet: View {
    let filter: ClipFilter
    let remove: () throws -> Void
    let cancel: () -> Void
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Remove \(filter.kind.title)?")
                .font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            Text("Remove \(filter.kind.title) from this track and all its clips? New clips added to this track will no longer receive it.")
                .fixedSize(horizontal: false, vertical: true)
            if let failure { Text(failure).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    do { try remove() }
                    catch { failure = "The effect could not be removed. \(error.localizedDescription)" }
                }
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(width: 420)
    }
}

// Only this view observes the live clock; effect controls remain stable during playback.
struct TrackCuttingBoardPlayhead: View {
    @AppStorage(AppPreferenceKey.timecodeFeedback) private var feedback = TimecodeFeedback.whenStopped
    let player: ProjectPlayerViewModel
    let points: [ProjectEditPoint]
    let markers: [TimelineMarker]
    let label: String
    let identifier: String
	let entry: ClipEditorEntryRequest?
    let onWindowReady: ((NSSlider) -> Void)?
    @ObservedObject private var clock: ProjectPlaybackClock

    init(player: ProjectPlayerViewModel, points: [ProjectEditPoint], markers: [TimelineMarker],
         label: String = "Track playhead", identifier: String = "trimato.track-editor.playhead",
		entry: ClipEditorEntryRequest? = nil,
         onWindowReady: ((NSSlider) -> Void)? = nil) {
        self.label = label
        self.identifier = identifier
		self.entry = entry
        self.onWindowReady = onWindowReady
        self.player = player
        self.points = points
        self.markers = markers
        self.clock = player.playbackClock
    }

    var body: some View {
        ZStack(alignment: .top) {
            NativePlayheadSlider(value: Binding(get: {
                player.duration.isPositive ? clock.time.seconds / player.duration.seconds : 0
            }, set: player.seek(toFraction:)), step: player.playbackFractionStep,
                label: label, identifier: identifier,
                spokenValue: { fraction in
                    player.isPlaying
                        ? player.spokenTimecode(at: ProjectTime(seconds: fraction * player.duration.seconds))
                        : player.playheadAccessibilityValue
                }, feedback: feedback, isMoving: { player.isPlayheadMoving },
				announcesValueChanges: { player.announcesPlayheadValueChanges },
				clipEntry: entry, onWindowReady: onWindowReady)
            Canvas { context, size in
                let boundaries = points.filter { $0.hasAudio || $0.hasVideo }.map(\.time)
                for time in boundaries where player.duration.isPositive {
                    let fraction = min(1, max(0, time.seconds / player.duration.seconds))
                    let x = 8 + max(0, size.width - 16) * fraction
                    context.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: 8)), with: .color(.secondary))
                }
            }
            .frame(height: 8)
            .offset(y: -8)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            ProjectMarkerIndicators(markers: markers, duration: player.duration)
                .frame(height: 12)
                .offset(y: -9)
        }
        .padding(.top, 8)
    }
}
