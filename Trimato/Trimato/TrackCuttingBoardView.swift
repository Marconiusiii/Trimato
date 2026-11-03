import AVFoundation
import Combine
import SwiftUI

@MainActor
final class TrackEffectsSession: ObservableObject, Identifiable {
    let id = UUID()
    let controller: ProjectController
    let scope: CuttingBoardScope
    @Published private(set) var track: TimelineTrack
    @Published private(set) var baseline: TrimatoProject
    @Published private(set) var filters: [ClipFilter]
    @Published private(set) var changedKinds: Set<ClipFilterKind> = []

    init(controller: ProjectController, track: TimelineTrack) {
        self.controller = controller
        self.track = track
        self.scope = .track(track.id)
        self.baseline = controller.project
        self.filters = track.effectDefaults
    }

    // A confirmed effect edit is a single project undo transaction.
    func commit(_ filter: ClipFilter) throws {
        let project = controller.project
        guard let current = project.track(id: track.id) else { throw TrackEffectsError.projectChanged }
        var filters = current.effectDefaults
        if let index = filters.firstIndex(where: { $0.kind == filter.kind }) { filters[index] = filter }
        else { filters.append(filter) }
        try controller.applyTrackEffects(trackID: track.id, filters: filters,
                                         applying: [filter.kind], expectedProject: project)
        refresh()
    }

    func commitRemoval(_ filter: ClipFilter) throws {
        let project = controller.project
        guard let current = project.track(id: track.id) else { throw TrackEffectsError.projectChanged }
        try controller.applyTrackEffects(trackID: track.id,
            filters: current.effectDefaults.filter { $0.kind != filter.kind },
            applying: [filter.kind], expectedProject: project, actionName: "Remove \(filter.kind.title)")
        refresh()
    }

    func refresh() {
        guard let current = controller.project.track(id: track.id) else { return }
        let project = controller.project
        if track != current { track = current }
        if filters != current.effectDefaults { filters = current.effectDefaults }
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

    func previewProject() throws -> TrimatoProject {
        var draft = baseline
        try draft.setTrackEffects(trackID: track.id, filters: filters, applying: changedKinds)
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
                                         applying: changedKinds, expectedProject: baseline)
    }
}

struct TrackCuttingBoardView: View {
    @ObservedObject var session: TrackEffectsSession
    @ObservedObject var player: ProjectPlayerViewModel
    private enum EffectFocus: Hashable { case add, enabled(UUID), edit(UUID), remove(UUID) }
    @FocusState private var effectKeyboardFocus: EffectFocus?
    @AccessibilityFocusState private var effectVoiceOverFocus: EffectFocus?
    @State private var returnEffectFocus: EffectFocus = .add
    @State private var removing: ClipFilter?
    @State private var removalFailure: String?
    @State private var editing: ClipFilter?
    @State private var adding = false
    @State private var trimmingSilences = false
    @State private var jumpInput: JumpToTimeInput?
    @State private var error: ApplicationMessageDescriptor?
    @AppStorage(AppPreferenceKey.showAudioWaveforms) private var showAudioWaveforms = false
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    @State private var waveformSamples: [Float] = []
    @State private var waveformLoading = false

    private var available: [ClipFilterKind] {
        ClipFilterKind.allCases.filter { $0.isAudio == (session.track.kind == .audio) && !session.filters.map(\.kind).contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CuttingBoardLayout(heading: "\(session.track.name) — Track Cutting Board", compact: true) {
                previewArea
            } controls: {
                playbackArea
            }
            markerControls.padding(.horizontal, 20)
            VStack(alignment: .leading, spacing: 12) {
                if player.isPreparing {
                    ProgressView("Preparing Track", value: player.preparationProgress ?? 0)
                    Button("Cancel Preparation") { player.cancelPreparation() }
                }
                if let message = player.errorMessage {
                    Text(message).textSelection(.enabled)
                    Button("Retry Preview", action: preparePreview)
                } else if player.preparationWasCancelled {
                    Button("Prepare Preview", action: preparePreview)
                }
                if session.track.kind == .audio {
                    Button("Trim Silences…") { player.stopMixerPlayback(); trimmingSilences = true }
                        .disabled(session.track.clips.isEmpty || player.isPreparing)
                }
                Text("Track Effects").font(.headline).accessibilityAddTraits(.isHeader)
                Button("Add Effect…") { returnEffectFocus = .add; clearEffectFocus(); player.stopMixerPlayback(); adding = true }
                    .disabled(available.isEmpty)
                    .focused($effectKeyboardFocus, equals: .add)
                    .accessibilityFocused($effectVoiceOverFocus, equals: .add)
                List(session.filters) { filter in
                    HStack {
                        Text(filter.kind.title)
                        Spacer()
                        Toggle("Enabled", isOn: Binding(get: { filter.enabled }, set: { enabled in
                            var updated = filter
                            updated.enabled = enabled
                            commit(updated)
                        }))
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("\(filter.kind.title) enabled")
                        .focused($effectKeyboardFocus, equals: .enabled(filter.id))
                        .accessibilityFocused($effectVoiceOverFocus, equals: .enabled(filter.id))
                        Button("Edit…") { beginEdit(filter, origin: .edit(filter.id)) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Edit \(filter.kind.title)")
                            .focused($effectKeyboardFocus, equals: .edit(filter.id))
                            .accessibilityFocused($effectVoiceOverFocus, equals: .edit(filter.id))
                        Button("Remove…") { beginRemoval(filter, origin: .remove(filter.id)) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(filter.kind.title)")
                            .focused($effectKeyboardFocus, equals: .remove(filter.id))
                            .accessibilityFocused($effectVoiceOverFocus, equals: .remove(filter.id))
                    }
                    .accessibilityActions {
                        Button("Edit…") { beginEdit(filter, origin: .enabled(filter.id)) }
                        Button(filter.enabled ? "Disable" : "Enable") { toggle(filter) }
                        Button("Remove…") { beginRemoval(filter, origin: .enabled(filter.id)) }
                    }
                }
                .frame(minHeight: 90, idealHeight: 150)
                .accessibilityLabel("Track Effects")
                HStack {
                    Spacer()
                    ContextualHelpButton(topic: .filters)
                }
            }.padding(.horizontal, 20).padding(.bottom, 12)
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 660, idealHeight: 840)
        .focusedObject(player)
        .sheet(item: $jumpInput) { input in
            JumpToTimeView(input: input, cancel: { jumpInput = nil }, seek: player.jump) { jumpInput = nil }
        }
        .sheet(isPresented: $trimmingSilences) {
            TrackTrimSilencesView(controller: session.controller, trackID: session.track.id,
                markedRange: player.exportRange, applied: { map in
                    player.remapAfterSilenceTrim(map)
                    session.refresh()
                })
        }
        .sheet(isPresented: $adding, onDismiss: restoreEffectFocus) {
            TrackEffectParametersSheet(kinds: available, filter: ClipFilter(kind: available.first ?? .tone), adding: true,
                save: { try session.commit($0); returnEffectFocus = .edit($0.id); adding = false }, cancel: { adding = false })
        }
        .sheet(item: $editing, onDismiss: restoreEffectFocus) { filter in
            TrackEffectParametersSheet(kinds: [filter.kind], filter: filter, adding: false,
                save: { try session.commit($0); editing = nil }, cancel: { editing = nil })
        }
        .sheet(item: $removing, onDismiss: restoreEffectFocus) { filter in
            VStack(alignment: .leading, spacing: 16) {
                Text("Remove \(filter.kind.title)?")
                    .font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
                Text("Remove \(filter.kind.title) from this track and all its clips? New clips added to this track will no longer receive it.")
                    .fixedSize(horizontal: false, vertical: true)
                if let removalFailure { Text(removalFailure).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Spacer()
                    Button("Cancel") { removing = nil }.keyboardShortcut(.cancelAction)
                    Button("Remove", role: .destructive) { remove(filter) }
                }
            }
            .padding(EditorTheme.dialogPadding)
            .frame(width: 420)
        }
        .applicationMessage(error) { error = nil; restoreEffectFocus() }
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
                VideoPlayerView(player: player.player).accessibilityHidden(true)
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

    private var playbackArea: some View {
        VStack(spacing: 10) {
            TrackCuttingBoardPlayhead(player: player, points: ProjectPlayerViewModel.editPoints(in: session.baseline, trackID: session.track.id), markers: session.track.markers)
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
            .accessibilityLabel("Track timecode")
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
            player.requestPreparation(project: project, mediaURLs: session.controller.resolvedMediaURLs(), initialTime: player.precisePlayhead)
            player.selectEditPointTrack(session.track.id, in: project)
        } catch {
            self.error = ApplicationMessageDescriptor(title: "Track Preview Failed", message: error.localizedDescription)
        }
    }

    @discardableResult
    private func commit(_ filter: ClipFilter) -> Bool {
        do {
            try session.commit(filter)
            return true
        } catch {
            self.error = ApplicationMessageDescriptor(title: "Track Effect Could Not Be Applied", message: error.localizedDescription)
            return false
        }
    }

    private func beginEdit(_ filter: ClipFilter, origin: EffectFocus) {
        returnEffectFocus = origin
        clearEffectFocus()
        player.stopMixerPlayback()
        editing = filter
    }

    private func beginRemoval(_ filter: ClipFilter, origin: EffectFocus) {
        returnEffectFocus = origin
        clearEffectFocus()
        player.stopMixerPlayback()
        removalFailure = nil
        removing = filter
    }

    private func toggle(_ filter: ClipFilter) {
        var updated = filter
        updated.enabled.toggle()
        commit(updated)
    }

    private func clearEffectFocus() {
        effectKeyboardFocus = nil
        effectVoiceOverFocus = nil
    }

    private func restoreEffectFocus() {
        clearEffectFocus()
        Task { @MainActor in
            await Task.yield()
            effectKeyboardFocus = returnEffectFocus
            effectVoiceOverFocus = returnEffectFocus
        }
    }

    private func remove(_ filter: ClipFilter) {
        let index = session.filters.firstIndex(where: { $0.id == filter.id }) ?? 0
        do {
            try session.commitRemoval(filter)
            if session.filters.isEmpty { returnEffectFocus = .add }
            else { returnEffectFocus = .enabled(session.filters[min(index, session.filters.count - 1)].id) }
            removing = nil
        } catch {
            removalFailure = "The effect could not be removed. \(error.localizedDescription)"
        }
    }

}

private struct TrackEffectParametersSheet: View {
    let kinds: [ClipFilterKind]
    @State var filter: ClipFilter
    let adding: Bool
    let save: (ClipFilter) throws -> Void
    @State private var failure: ApplicationMessageDescriptor?
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(adding ? "Add Effect" : filter.kind.title).font(.title2)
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
            NativeModalActions(helpTopic: .filters, primaryTitle: adding ? "Add" : "Apply", primaryEnabled: true,
                cancel: cancel, primary: {
                    do { try filter.validate(); try save(filter) }
                    catch { failure = ApplicationMessageDescriptor(title: "Track Effect Could Not Be Applied", message: error.localizedDescription) }
                })
        }
        .padding(EditorTheme.dialogPadding).frame(width: 620)
        .applicationMessage(failure) { failure = nil }
        .pendingQuitDraft(filter, validate: { try filter.validate() }, apply: { try save(filter) })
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
    let onWindowReady: ((NSSlider) -> Void)?
    @ObservedObject private var clock: ProjectPlaybackClock

    init(player: ProjectPlayerViewModel, points: [ProjectEditPoint], markers: [TimelineMarker],
         label: String = "Track playhead", identifier: String = "trimato.track-editor.playhead",
         onWindowReady: ((NSSlider) -> Void)? = nil) {
        self.label = label
        self.identifier = identifier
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
                announcesValueChanges: { player.announcesPlayheadValueChanges }, onWindowReady: onWindowReady)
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
