import AVFoundation
import Combine
import SwiftUI

struct TrackTrimSilencesView: View {
    let controller: ProjectController
    let trackID: UUID
    let markedRange: ProjectTimeRange?
    let applied: (SilenceTimeMap) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SilenceTrimSettings()
    @State private var markedOnly = false
    @State private var scope = TrackSilenceRippleScope.linkedTracks
    @State private var analysis: TrackSilenceAnalysis?
    @State private var included: Set<Int> = []
    @State private var selected: Int?
    @State private var candidate: TrackSilenceEdit?
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var busy = false
    @State private var message = ""
    @State private var previewRequested = false
    @State private var auditionRange: ProjectTimeRange?
    @StateObject private var preview = ProjectPlayerViewModel()

    private struct Pause: Identifiable {
        let id: Int
        let range: ProjectTimeRange
    }
    private var pauses: [Pause] {
        analysis?.pauses.enumerated().map { Pause(id: $0.offset, range: $0.element) } ?? []
    }
    private var ready: Bool {
        previewRequested && !busy && !preview.isPreparing && preview.canControlPlayback && preview.errorMessage == nil && !preview.preparationWasCancelled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trim Track Silences").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            Form {
                Toggle("Only between In and Out", isOn: $markedOnly).disabled(markedRange == nil)
                SilenceTrimSettingsControls(settings: $settings)
                Picker("Other Tracks", selection: $scope) {
                    ForEach(TrackSilenceRippleScope.allCases) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.columns).disabled(busy)
            Button(busy ? "Cancel Search" : "Find Pauses") {
                if busy { invalidateAnalysis() } else { analyze() }
            }
            if busy { ProgressView("Finding pauses…") }
            if let analysis {
                Text("Found \(analysis.pauses.count) pauses.")
                pausesTable
                HStack {
                    Button("Play Selected Pause", action: audition).disabled(selected == nil || busy)
                    Button("Prepare Trimmed Preview", action: preparePreview).disabled(included.isEmpty || busy)
                }
            }
            if preview.isPreparing {
                ProgressView("Preparing preview…", value: preview.preparationProgress ?? 0)
                Button("Cancel Preview") { invalidatePreview() }
            }
            if let candidate {
                Text(summary(candidate))
                if candidate.removedTransitionCount > 0 {
                    Text("\(candidate.removedTransitionCount) transitions no longer fit and will be removed.")
                }
            }
            if !message.isEmpty { Text(message).fixedSize(horizontal: false, vertical: true) }
            if let error = preview.errorMessage { Text(error).fixedSize(horizontal: false, vertical: true) }
            if controller.project.tracks.contains(where: { $0.kind == .video && !$0.clips.isEmpty }) {
                VideoPlayerView(player: preview.player).frame(height: 140).accessibilityHidden(true)
            }
            HStack {
                Button(preview.isPlaying ? "Pause Preview" : "Play Preview") { preview.toggleMixerPlayback() }
                    .disabled(!ready)
                Button("Go to Start", action: preview.goToStart).disabled(!ready)
            }
            HStack(spacing: EditorTheme.actionSpacing) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Trim Pauses", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(candidate == nil || !ready || included.isEmpty)
                ContextualHelpButton(topic: .trimSilences)
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 640, idealWidth: 720)
        .onAppear { markedOnly = markedRange != nil; preview.scopeKeyboardCommands(to: { false }) }
        .onChange(of: settings) { invalidateAnalysis() }
        .onChange(of: markedOnly) { invalidateAnalysis() }
        .onChange(of: scope) { invalidatePreview() }
        .onChange(of: preview.isPreparing) {
            if ready, let range = auditionRange { auditionRange = nil; preview.playCaptionRange(range) }
        }
        .onReceive(controller.document.objectWillChange.receive(on: RunLoop.main)) {
            if let analysis, analysis.project != controller.project {
                invalidateAnalysis()
                message = TrackSilenceTrimError.changedProject.localizedDescription
            }
        }
        .onDisappear { invalidateAnalysis() }
    }

    private func summary(_ edit: TrackSilenceEdit) -> String {
        let seconds = edit.map.removedDuration.seconds.formatted(.number.precision(.fractionLength(0...2)))
        return "\(included.count) pauses selected; \(seconds) seconds removed from \(edit.affectedTrackIDs.count) tracks."
    }

    private var pausesTable: some View {
        Table(pauses, selection: $selected) {
            TableColumn("Trim") { (pause: Pause) in
                Toggle("Trim pause \(pause.id + 1)", isOn: pauseBinding(pause.id))
            }.width(140)
            TableColumn("Start") { (pause: Pause) in
                Text(ProjectTimecodeFormatter.string(pause.range.start))
            }
            TableColumn("Duration") { (pause: Pause) in
                Text(ProjectTimecodeFormatter.string(pause.range.duration))
            }
        }
        .accessibilityLabel("Detected Pauses")
        .frame(minHeight: 100, idealHeight: 150)
    }

    private func pauseBinding(_ id: Int) -> Binding<Bool> {
        Binding(get: { included.contains(id) }, set: { include in
            if include { included.insert(id) } else { included.remove(id) }
            invalidatePreview()
        })
    }

    private func invalidatePreview() {
        preview.stopMixerPlayback()
        preview.cancelPreparation()
        candidate = nil
        previewRequested = false
        auditionRange = nil
        message = ""
    }

    private func invalidateAnalysis() {
        generation = UUID()
        task?.cancel(); task = nil; busy = false
        invalidatePreview()
        analysis = nil; included = []; selected = nil
    }

    private func analyze() {
        invalidateAnalysis()
        let token = generation
        let project = controller.project
        let urls = controller.resolvedMediaURLs()
        let selection = markedOnly ? markedRange : nil
        busy = true
        task = Task { @MainActor in
            do {
                let result = try await TrackSilenceTrimmer.analyze(project: project, trackID: trackID,
                    urls: urls, selection: selection, settings: settings)
                try Task.checkCancellation()
                guard generation == token else { return }
                guard controller.project == project else { throw TrackSilenceTrimError.changedProject }
                analysis = result
                included = Set(result.pauses.indices)
                selected = result.pauses.indices.first
                if result.pauses.isEmpty { message = "No pauses to trim were found with these settings." }
                busy = false; task = nil
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                message = error.localizedDescription; busy = false; task = nil
            }
        }
    }

    private func audition() {
        guard let analysis, let selected, analysis.pauses.indices.contains(selected) else { return }
        invalidatePreview()
        let range = analysis.pauses[selected]
        let start = max(.zero, range.start - ProjectTime(seconds: 0.3))
        let end = min(analysis.project.duration, range.end + ProjectTime(seconds: 0.3))
        auditionRange = ProjectTimeRange(start: start, duration: end - start)
        previewRequested = true
        preview.prepare(project: analysis.project, mediaURLs: controller.resolvedMediaURLs(), initialTime: start)
    }

    private func preparePreview() {
        guard let analysis else { return }
        invalidatePreview()
        do {
            guard controller.project == analysis.project else { throw TrackSilenceTrimError.changedProject }
            let edit = try analysis.edit(including: included, scope: scope)
            candidate = edit
            previewRequested = true
            preview.prepare(project: edit.project, mediaURLs: controller.resolvedMediaURLs())
        } catch { message = error.localizedDescription }
    }

    private func apply() {
        guard let candidate, ready else { return }
        do {
            try controller.applyTrackSilenceTrim(candidate)
            applied(candidate.map)
            dismiss()
        } catch { message = error.localizedDescription }
    }
}
