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

    private var selected: ClipFilter? { session.filters.first { $0.id == selection } }
    private var available: [ClipFilterKind] {
        ClipFilterKind.allCases.filter { $0.isAudio == (session.track.kind == .audio) && !session.filters.map(\.kind).contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(session.track.name) — Track Cutting Board")
                .font(.title2)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if session.track.kind == .video {
                        VideoPlayerView(player: player.player).frame(height: 180)
                    }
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
                    MixerPlaybackControls(player: player, play: player.toggleMixerPlayback)
                    Button("Jump to Time…") { jumpInput = player.prepareJumpToTime() }
                        .disabled(!player.canControlPlayback)
                    HStack {
                        Button("Previous Edit Point", action: player.goToPreviousEdit)
                        Button("Next Edit Point", action: player.goToNextEdit)
                        Button("Reverse Playback", action: player.pressJ)
                        Button("Forward Playback", action: player.pressL)
                    }.disabled(!player.canControlPlayback)
                }
            }
            .frame(maxHeight: 380)
            Text("Track Clips").font(.headline)
            Table(session.track.sortedClips) {
                TableColumn("Clip", value: \.displayName)
                TableColumn("Start") { clip in Text(ProjectTimecodeFormatter.string(clip.timelineStart)) }
                TableColumn("Duration") { clip in Text(ProjectTimecodeFormatter.string(clip.duration)) }
            }.frame(minHeight: 80, idealHeight: 100)
            Text("Track Effects").font(.headline)
            Table(session.filters, selection: $selection) {
                TableColumn("Effect") { filter in Text(filter.kind.title) }
                TableColumn("Status") { filter in Text(filter.enabled ? "Enabled" : "Disabled") }
            }.frame(minHeight: 90, idealHeight: 110)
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
        }
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 660, idealHeight: 840)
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
