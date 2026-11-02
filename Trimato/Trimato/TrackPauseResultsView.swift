import SwiftUI

struct TrackPauseResultsView: View {
    let controller: ProjectController
    let analysis: TrackSilenceAnalysis
    let scope: TrackSilenceRippleScope
    let applied: (SilenceTimeMap) -> Void
    let frames: Bool
    let milliseconds: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [TrackPauseDraft]
    @State private var candidate: TrackSilenceEdit?
    @State private var failure: TrackSilenceNotice?
    @State private var previewRequested = false
    @State private var auditionRange: ProjectTimeRange?
    @StateObject private var preview = ProjectPlayerViewModel()

    init(controller: ProjectController, analysis: TrackSilenceAnalysis, scope: TrackSilenceRippleScope,
         applied: @escaping (SilenceTimeMap) -> Void) {
        self.controller = controller
        self.analysis = analysis
        self.scope = scope
        self.applied = applied
        frames = AppPreferences.timecodeStyle == .frames
        milliseconds = AppPreferences.showMilliseconds()
        _drafts = State(initialValue: analysis.pauses.enumerated().map {
            TrackPauseDraft(id: $0.offset, range: $0.element, project: analysis.project,
                frames: AppPreferences.timecodeStyle == .frames, milliseconds: AppPreferences.showMilliseconds())
        })
    }

    private var ready: Bool {
        previewRequested && !preview.isPreparing && preview.canControlPlayback &&
            preview.errorMessage == nil && !preview.preparationWasCancelled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(drafts.isEmpty ? "No Pauses Found" : (drafts.count == 1 ? "Review 1 Pause" : "Review \(drafts.count) Pauses"))
                .font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            if drafts.isEmpty {
                Text("No pauses matched these settings. Lower Shortest pause to trim or raise Quiet level to include more pauses.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                pausesTable
                Button("Prepare Trimmed Preview", action: preparePreview)
                    .disabled(!drafts.contains(where: \.included) || preview.isPreparing)
                if preview.isPreparing {
                    ProgressView("Preparing preview…", value: preview.preparationProgress ?? 0)
                    Button("Cancel Preview", action: invalidatePreview)
                }
                if let candidate {
                    Text(summary(candidate))
                    if candidate.removedTransitionCount > 0 {
                        Text("\(candidate.removedTransitionCount) transitions no longer fit and will be removed.")
                    }
                }
                if analysis.project.tracks.contains(where: { $0.kind == .video && !$0.clips.isEmpty }) {
                    VideoPlayerView(player: preview.player).frame(height: 140).accessibilityHidden(true)
                }
                HStack {
                    Button(preview.isPlaying ? "Pause Preview" : "Play Preview") { preview.toggleMixerPlayback() }
                        .disabled(!ready)
                    Button("Go to Start", action: preview.goToStart).disabled(!ready)
                }
            }
            HStack(spacing: EditorTheme.actionSpacing) {
                Spacer()
                Button("Back to Settings") { dismiss() }.keyboardShortcut(.cancelAction)
                if !drafts.isEmpty {
                    Button("Trim Pauses", action: apply).keyboardShortcut(.defaultAction)
                        .disabled(candidate == nil || !ready)
                }
                ContextualHelpButton(topic: .trimSilences)
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 720, idealWidth: 820)
        .sheet(item: $failure) { notice in TrackSilenceNoticeView(notice: notice) }
        .onAppear { preview.scopeKeyboardCommands(to: { false }) }
        .onChange(of: preview.isPreparing) {
            if ready, let range = auditionRange { auditionRange = nil; preview.playCaptionRange(range) }
        }
        .onChange(of: preview.errorMessage) {
            if let message = preview.errorMessage {
                failure = TrackSilenceNotice(title: "Could Not Prepare Preview", message: message)
            }
        }
        .onDisappear { invalidatePreview() }
    }

    private var pausesTable: some View {
        Table(drafts) {
            TableColumn("Trim") { (pause: TrackPauseDraft) in
                Toggle("Trim pause \(pause.id + 1)", isOn: binding(pause.id, \.included))
            }.width(min: 120, ideal: 140)
            TableColumn(frames ? "In (Frames)" : "In (Timecode)") { (pause: TrackPauseDraft) in
                TextField("Pause \(pause.id + 1) In", text: binding(pause.id, \.inText))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Pause \(pause.id + 1) In")
            }.width(min: 150, ideal: 180)
            TableColumn(frames ? "Out (Frames)" : "Out (Timecode)") { (pause: TrackPauseDraft) in
                TextField("Pause \(pause.id + 1) Out", text: binding(pause.id, \.outText))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Pause \(pause.id + 1) Out")
            }.width(min: 150, ideal: 180)
            TableColumn("Preview") { (pause: TrackPauseDraft) in
                Button("Preview pause \(pause.id + 1)") { audition(pause.id) }
                    .disabled(preview.isPreparing)
            }.width(min: 150, ideal: 170)
        }
        .accessibilityLabel("Detected Pauses")
        .frame(minHeight: 160, idealHeight: 240)
    }

    private func binding<Value>(_ id: Int, _ keyPath: WritableKeyPath<TrackPauseDraft, Value>) -> Binding<Value> {
        Binding(get: { drafts[id][keyPath: keyPath] }, set: { value in
            drafts[id][keyPath: keyPath] = value
            invalidatePreview()
        })
    }

    private func invalidatePreview() {
        preview.stopMixerPlayback()
        preview.cancelPreparation()
        candidate = nil
        previewRequested = false
        auditionRange = nil
    }

    private func checkedAnalysis() throws -> TrackSilenceAnalysis {
        guard controller.project == analysis.project else { throw TrackSilenceTrimError.changedProject }
        return try analysis.reviewed(drafts, frames: frames, milliseconds: milliseconds)
    }

    private func audition(_ id: Int) {
        invalidatePreview()
        do {
            _ = try checkedAnalysis()
            let range = try drafts[id].range(in: analysis, frames: frames, milliseconds: milliseconds)
            let start = max(.zero, range.start - ProjectTime(seconds: 0.3))
            let end = min(analysis.project.duration, range.end + ProjectTime(seconds: 0.3))
            auditionRange = ProjectTimeRange(start: start, duration: end - start)
            previewRequested = true
            preview.prepare(project: analysis.project, mediaURLs: controller.resolvedMediaURLs(), initialTime: start)
        } catch { show(error) }
    }

    private func preparePreview() {
        invalidatePreview()
        do {
            let reviewed = try checkedAnalysis()
            let edit = try reviewed.edit(including: Set(reviewed.pauses.indices), scope: scope)
            candidate = edit
            previewRequested = true
            preview.prepare(project: edit.project, mediaURLs: controller.resolvedMediaURLs())
        } catch { show(error) }
    }

    private func apply() {
        guard let candidate, ready else { return }
        do {
            try controller.applyTrackSilenceTrim(candidate)
            applied(candidate.map)
            dismiss()
        } catch { show(error) }
    }

    private func show(_ error: Error) {
        failure = TrackSilenceNotice(title: "Could Not Use Pause Edits", message: error.localizedDescription)
    }

    private func summary(_ edit: TrackSilenceEdit) -> String {
        let seconds = edit.map.removedDuration.seconds.formatted(.number.precision(.fractionLength(0...2)))
        let count = drafts.filter(\.included).count
        let pauseWord = count == 1 ? "pause" : "pauses"
        let secondWord = edit.map.removedDuration.seconds == 1 ? "second" : "seconds"
        let tracks = edit.affectedTrackIDs.count
        let trackWord = tracks == 1 ? "track" : "tracks"
        return "\(count) \(pauseWord) selected; \(seconds) \(secondWord) removed from \(tracks) \(trackWord)."
    }
}
