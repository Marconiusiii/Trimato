import AVFoundation
import Combine
import SwiftUI

@MainActor
final class TrackEffectsSession: ObservableObject, Identifiable {
    let id = UUID()
    let controller: ProjectController
    let scope: CuttingBoardScope
    let track: TimelineTrack
    let baseline: TrimatoProject
    @Published private(set) var filters: [ClipFilter]
    @Published private(set) var changedKinds: Set<ClipFilterKind> = []

    init(controller: ProjectController, track: TimelineTrack) {
        self.controller = controller
        self.track = track
        self.scope = .track(track.id)
        self.baseline = controller.project
        self.filters = track.effectDefaults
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
    let close: () -> Void
    @StateObject private var player = ProjectPlayerViewModel()
    @State private var selection: UUID?
    @State private var editing: ClipFilter?
    @State private var adding = false
    @State private var jumpInput: JumpToTimeInput?
    @State private var error: ApplicationMessageDescriptor?
    @AppStorage(AppPreferenceKey.showAudioWaveforms) private var showAudioWaveforms = false
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    @State private var waveformSamples: [Float] = []
    @State private var waveformLoading = false

    private var selected: ClipFilter? { session.filters.first { $0.id == selection } }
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
            TabView {
                markerControls.padding(8).tabItem { Text("Markers") }
            }
            .frame(height: 170)
            .padding(.horizontal, 20)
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
                Text("Track Effects").font(.headline)
                Table(session.filters, selection: $selection) {
                    TableColumn("Effect") { filter in Text(filter.kind.title) }
                    TableColumn("Status") { filter in Text(filter.enabled ? "Enabled" : "Disabled") }
                }.frame(minHeight: 90, idealHeight: 110)
                    .accessibilityLabel("Track Effects")
                HStack {
                    Button("Add Effect…") { player.stopMixerPlayback(); adding = true }
                        .disabled(available.isEmpty)
                    Button("Edit Effect…") { player.stopMixerPlayback(); editing = selected }
                        .disabled(selected == nil)
                    Button(selected?.enabled == false ? "Enable Effect" : "Disable Effect") {
                        if var filter = selected { filter.enabled.toggle(); session.set(filter) }
                    }.disabled(selected == nil)
                    Button("Remove Effect") { if let filter = selected { session.remove(filter); selection = nil } }
                        .disabled(selected == nil)
                }
                HStack {
                    Button("Reapply Selected Effect") { if let filter = selected { session.set(filter) } }
                        .disabled(selected == nil)
                    Button("Reapply All Effects") { session.reapplyAll() }
                        .disabled(session.filters.isEmpty)
                }
                NativeModalActions(helpTopic: .filters, primaryTitle: "Apply Track Effects", primaryEnabled: session.hasChanges,
                    cancel: close, primary: apply)
            }.padding(.horizontal, 20).padding(.bottom, 12)
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 660, idealHeight: 840)
        .focusedObject(player)
        .toolbar {
            ToolbarItemGroup {
                Group {
                    Button("Go to start", systemImage: "backward.end.fill", action: player.goToStart)
                    Button("Previous edit point", systemImage: "chevron.left.2", action: player.goToPreviousEdit)
                    Button("Next edit point", systemImage: "chevron.right.2", action: player.goToNextEdit)
                    Button("Go to end", systemImage: "forward.end.fill", action: player.goToEnd)
                }.disabled(!player.canControlPlayback)
            }
        }
        .interactiveDismissDisabled(session.hasChanges)
        .sheet(item: $jumpInput) { input in
            JumpToTimeView(input: input, cancel: { jumpInput = nil }, seek: player.jump) { jumpInput = nil }
        }
        .sheet(isPresented: $adding) {
            TrackEffectParametersSheet(kinds: available, filter: ClipFilter(kind: available.first ?? .tone), adding: true,
                save: { session.set($0); selection = $0.id; adding = false }, cancel: { adding = false })
        }
        .sheet(item: $editing) { filter in
            TrackEffectParametersSheet(kinds: [filter.kind], filter: filter, adding: false,
                save: { session.set($0); editing = nil }, cancel: { editing = nil })
        }
        .applicationMessage(error) { error = nil }
        .task {
            // The document's player must not compete with this isolated audition.
            session.registerQuitDraft(close: close)
            session.controller.projectPlayer?.stopMixerPlayback()
            player.scopeKeyboardCommands(to: { false })
            preparePreview()
        }
        .onChange(of: session.filters) { preparePreview() }
        .onChange(of: session.changedKinds) { preparePreview() }
        .onDisappear { session.unregisterQuitDraft(); player.stopMixerPlayback(); player.cancelPreparation() }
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
        GroupBox("Markers") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Mark In", action: player.markIn)
                    Text("In: \(player.inMarkerDisplay)").monospacedDigit()
                    Button("Clear In", action: player.clearIn).disabled(player.inMarker == nil)
                }
                HStack {
                    Button("Mark Out", action: player.markOut)
                    Text("Out: \(player.outMarkerDisplay)").monospacedDigit()
                    Button("Clear Out", action: player.clearOut).disabled(player.outMarker == nil)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(!player.canControlPlayback)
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

    private func apply() {
        do { try session.apply(); close() }
        catch { self.error = ApplicationMessageDescriptor(title: "Track Effects Could Not Be Applied", message: error.localizedDescription) }
    }
}

private struct TrackEffectParametersSheet: View {
    let kinds: [ClipFilterKind]
    @State var filter: ClipFilter
    let adding: Bool
    let save: (ClipFilter) -> Void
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
                cancel: cancel, primary: { save(filter) })
        }
        .padding(EditorTheme.dialogPadding).frame(width: 620)
        .pendingQuitDraft(filter, validate: { try filter.validate() }, apply: { save(filter) })
    }
}

// Only this view observes the live clock; effect controls remain stable during playback.
private struct TrackCuttingBoardPlayhead: View {
    @AppStorage(AppPreferenceKey.timecodeFeedback) private var feedback = TimecodeFeedback.whenStopped
    let player: ProjectPlayerViewModel
    let points: [ProjectEditPoint]
    let markers: [TimelineMarker]
    @ObservedObject private var clock: ProjectPlaybackClock

    init(player: ProjectPlayerViewModel, points: [ProjectEditPoint], markers: [TimelineMarker]) {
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
                label: "Track playhead", identifier: "trimato.track-editor.playhead",
                spokenValue: { fraction in
                    player.isPlaying
                        ? player.spokenTimecode(at: ProjectTime(seconds: fraction * player.duration.seconds))
                        : player.playheadAccessibilityValue
                }, feedback: feedback, isMoving: { player.isPlayheadMoving },
                announcesValueChanges: { player.announcesPlayheadValueChanges })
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
