import AppKit
import Combine
import SwiftUI

struct TrimPauseCompletion {
    let map: SilenceTimeMap
    let pauseCount: Int
    let removedDuration: ProjectTime

    var message: String {
        let seconds = removedDuration.seconds.formatted(.number.precision(.fractionLength(0...3)))
        let pauses = pauseCount == 1 ? "pause" : "pauses"
        let unit = removedDuration.seconds == 1 ? "second" : "seconds"
        return "Trimmed \(pauseCount) \(pauses). Removed \(seconds) \(unit)."
    }
}

private struct TrimAnnouncementKey: EnvironmentKey {
    static let defaultValue: @MainActor (NSWindow, String) -> Void = { window, message in
        NSAccessibility.post(element: window, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

extension EnvironmentValues {
    var announceTrimCompletion: @MainActor (NSWindow, String) -> Void {
        get { self[TrimAnnouncementKey.self] }
        set { self[TrimAnnouncementKey.self] = newValue }
    }
}

@MainActor
final class TrimCompletionDelivery: ObservableObject {
    private var pending: String?
    private var scheduled = false

    func completed(_ message: String) { pending = message }

    func schedule(isReady: @escaping @MainActor () -> Bool,
                  announce: @escaping @MainActor (String) -> Void) {
        guard pending != nil, !scheduled else { return }
        scheduled = true
        // Leave the sheet/window callback before checking the destination again.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard isReady(), let message = self.pending else { return }
            self.pending = nil
            announce(message)
        }
    }
}

struct TrimPauseSheet<Sheet: View>: ViewModifier {
    @Binding var presented: Bool
    let boardWindow: () -> NSWindow?
    @ViewBuilder let sheet: (@escaping (TrimPauseCompletion) -> Void) -> Sheet
    @Environment(\.announceTrimCompletion) private var announce
    @StateObject private var delivery = TrimCompletionDelivery()

    func body(content: Content) -> some View {
        content.sheet(isPresented: $presented, onDismiss: announceIfDismissed) {
            sheet { delivery.completed($0.message) }
        }
        .onChange(of: presented) { _, _ in announceIfDismissed() }
        // SwiftUI dismissal and AppKit detachment can arrive in either order.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            .receive(on: RunLoop.main)) { note in
            if let window = note.object as? NSWindow, window === boardWindow() { announceIfDismissed() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .receive(on: RunLoop.main)) { note in
            if let window = note.object as? NSWindow, window === boardWindow() { announceIfDismissed() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)) { _ in announceIfDismissed() }
    }

    private func announceIfDismissed() {
        delivery.schedule(isReady: {
            guard !presented, let window = boardWindow() else { return false }
            return NSApp.isActive && window.isKeyWindow && window.attachedSheet == nil
        }, announce: { message in
            guard let window = boardWindow() else { return }
            announce(window, message)
        })
    }
}

struct TrackPauseResultsView: View {
    let validate: () throws -> Void
    let mediaURLs: () -> [UUID: URL]
    enum Destination {
        case track((TrackSilenceEdit) throws -> Void)
        case clip((TrackSilenceEdit) async throws -> Void)
    }
    let destination: Destination
    let projectEdit: ((TrackSilenceEdit) throws -> TrackSilenceEdit)?
    @State private var applying = false
    let analysis: TrackSilenceAnalysis
    let scope: TrackSilenceRippleScope
    let applied: (TrimPauseCompletion) -> Void
    let frames: Bool
    let milliseconds: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [TrackPauseDraft]
    @State private var timeEditor: TrackPauseTimeRequest?
    @State private var restoreTimeFocus: (() -> Void)?
    @State private var candidate: TrackSilenceEdit?
    @State private var mappedEdit: TrackSilenceEdit?
    @State private var editProblem: String?
    @State private var failure: TrackSilenceNotice?
    @State private var previewRequested = false
    @State private var generating = false
    @State private var editPoints: [ProjectEditPoint] = []
    private enum FocusTarget: Hashable { case generate, progress }
    @FocusState private var keyboardFocus: FocusTarget?
    @AccessibilityFocusState private var voiceOverFocus: FocusTarget?
    @State private var auditionRange: ProjectTimeRange?
    @StateObject private var preview = ProjectPlayerViewModel()
    @StateObject private var pausePreview = ProjectPlayerViewModel()

    init(controller: ProjectController, analysis: TrackSilenceAnalysis, scope: TrackSilenceRippleScope,
         applied: @escaping (TrimPauseCompletion) -> Void) {
        self.init(analysis: analysis, scope: scope, validate: {
            guard controller.project == analysis.project else { throw TrackSilenceTrimError.changedProject }
        }, mediaURLs: controller.resolvedMediaURLs, destination: .track(controller.applyTrackSilenceTrim), applied: applied)
    }

    init(analysis: TrackSilenceAnalysis, scope: TrackSilenceRippleScope = .linkedTracks,
         validate: @escaping () throws -> Void, mediaURLs: @escaping () -> [UUID: URL],
         destination: Destination, projectEdit: ((TrackSilenceEdit) throws -> TrackSilenceEdit)? = nil,
         applied: @escaping (TrimPauseCompletion) -> Void) {
        self.validate = validate
        self.mediaURLs = mediaURLs
        self.destination = destination
        self.projectEdit = projectEdit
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
        previewRequested && !generating && !preview.isPreparing && preview.canControlPlayback &&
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
                if generating {
                    ProgressView("Preparing Preview…")
                        .progressViewStyle(.circular)
                        .focusable()
                        .focused($keyboardFocus, equals: .progress)
                        .accessibilityFocused($voiceOverFocus, equals: .progress)
                        .task {
                            keyboardFocus = .progress
                            voiceOverFocus = .progress
                            await Task.yield()
                            guard generating, let candidate, !Task.isCancelled else { return }
                            preview.prepare(project: candidate.project, mediaURLs: mediaURLs())
                        }
                    Button("Cancel Generation") { invalidatePreview(); focusGenerate() }
                } else if candidate != nil && ready {
                    TrackCuttingBoardPlayhead(player: preview, points: editPoints, markers: [],
                        label: "Trim preview playhead", identifier: "trimato.silence.preview-playhead",
                        onWindowReady: activateTimeline)
                } else {
                    Button("Generate Trim Preview", action: preparePreview)
                        .focused($keyboardFocus, equals: .generate)
                        .accessibilityFocused($voiceOverFocus, equals: .generate)
                        .disabled(candidate == nil || preview.isPreparing)
                }
                if pausePreview.isPreparing {
                    ProgressView("Preparing Pause Preview…")
                    Button("Cancel Pause Preview") { pausePreview.cancelPreparation(); auditionRange = nil }
                }
                if let candidate = mappedEdit ?? candidate {
                    Text(summary(candidate))
                    if candidate.removedTransitionCount > 0 {
                        Text("\(candidate.removedTransitionCount) transitions no longer fit and will be removed.")
                    }
                }
                if let editProblem { Text(editProblem) }
                if analysis.project.tracks.contains(where: { $0.kind == .video && !$0.clips.isEmpty }) {
                    VideoPlayerView(player: pausePreview.isPlaying ? pausePreview.player : preview.player)
                        .frame(height: 140).accessibilityHidden(true)
                }

            }
            HStack(spacing: EditorTheme.actionSpacing) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if !drafts.isEmpty {
                    Button("Trim Pauses", action: apply).keyboardShortcut(.defaultAction)
                        .disabled(candidate == nil)
                }
                ContextualHelpButton(topic: .trimSilences)
            }
        }
        .disabled(applying)
        .interactiveDismissDisabled(applying)
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 720, idealWidth: 820)
        .sheet(item: $failure, onDismiss: { focusGenerate() }) { notice in
            TrackSilenceNoticeView(notice: notice)
        }
        .sheet(item: $timeEditor, onDismiss: {
            let restore = restoreTimeFocus
            restoreTimeFocus = nil
            Task { @MainActor in
                await Task.yield()
                restore?()
            }
        }) { request in
            TrackPauseTimeEditor(request: request, frames: frames) { value in
                guard let index = drafts.firstIndex(where: { $0.id == request.draftID }) else { return }
                let previous = request.isIn ? drafts[index].inText : drafts[index].outText
                guard previous != value else { return }
                if request.isIn { drafts[index].inText = value }
                else { drafts[index].outText = value }
                refreshEdit()
            }
        }
        .onAppear {
            refreshEdit()
            preview.scopeKeyboardCommands(to: { false })
            pausePreview.scopeKeyboardCommands(to: { false })
        }
        .onChange(of: preview.isPreparing) {
            if !preview.isPreparing, previewRequested, preview.canControlPlayback,
               preview.errorMessage == nil, !preview.preparationWasCancelled {
                if generating {
                    preview.setPreviewEditPoints(editPoints)
                    generating = false
                }
            }
        }
        .onChange(of: pausePreview.isPreparing) {
            if !pausePreview.isPreparing, pausePreview.canControlPlayback, pausePreview.errorMessage == nil,
               !pausePreview.preparationWasCancelled, let range = auditionRange {
                auditionRange = nil
                pausePreview.playCaptionRange(range)
            }
        }
        .onChange(of: preview.isPlaying) {
            if preview.isPlaying { pausePreview.stopMixerPlayback() }
        }
        .onChange(of: pausePreview.errorMessage) {
            if let message = pausePreview.errorMessage {
                invalidatePreview()
                failure = TrackSilenceNotice(title: "Could Not Preview Pause", message: message)
            }
        }
        .onChange(of: preview.errorMessage) {
            if let message = preview.errorMessage {
                invalidatePreview()
                failure = TrackSilenceNotice(title: "Could Not Prepare Preview", message: message)
            }
        }
        .onDisappear { invalidatePreview() }
    }

    private var pausesTable: some View {
        TrackPauseTable(drafts: drafts, frames: frames,
            previewEnabled: !pausePreview.isPreparing && !generating,
            changed: { draft in
                guard let index = drafts.firstIndex(where: { $0.id == draft.id }) else { return }
                drafts[index] = draft
                refreshEdit()
            }, audition: audition, editTime: { request in
                preview.stopMixerPlayback()
                pausePreview.stopMixerPlayback()
                restoreTimeFocus = request.restoreFocus
                timeEditor = request
            })
            .frame(minHeight: 160, idealHeight: 240)
    }

    private func invalidatePreview() {
        generating = false
        preview.scopeKeyboardCommands(to: { false })
        preview.stopMixerPlayback()
        preview.cancelPreparation()
        pausePreview.stopMixerPlayback()
        pausePreview.cancelPreparation()
        previewRequested = false
        auditionRange = nil
    }

    private func refreshEdit() {
        invalidatePreview()
        candidate = nil
        mappedEdit = nil
        editProblem = nil
        guard drafts.contains(where: \.included) else { return }
        do {
            let reviewed = try checkedAnalysis()
            // A clips preview contains only the selection and its companion tracks.
            // All of that media follows the cuts, even with Other Tracks set to Leave Alone.
            let previewScope: TrackSilenceRippleScope = projectEdit == nil ? scope : .wholeProject
            let edit = try reviewed.edit(including: Set(reviewed.pauses.indices), scope: previewScope)
            mappedEdit = try projectEdit?(edit)
            candidate = edit
        } catch {
            editProblem = error.localizedDescription
        }
    }

    private func checkedAnalysis() throws -> TrackSilenceAnalysis {
        try validate()
        return try analysis.reviewed(drafts, frames: frames, milliseconds: milliseconds)
    }

    private func audition(_ id: Int) {
        preview.stopMixerPlayback()
        pausePreview.stopMixerPlayback()
        pausePreview.cancelPreparation()
        auditionRange = nil
        do {
            _ = try checkedAnalysis()
            let range = try drafts[id].range(in: analysis, frames: frames, milliseconds: milliseconds)
            let start = max(.zero, range.start - ProjectTime(seconds: 0.3))
            let end = min(analysis.project.duration, range.end + ProjectTime(seconds: 0.3))
            auditionRange = ProjectTimeRange(start: start, duration: end - start)
            pausePreview.prepare(project: analysis.project, mediaURLs: mediaURLs(), initialTime: start)
        } catch { show(error) }
    }

    private func preparePreview() {
        invalidatePreview()
        do {
            guard let edit = candidate else { return }
            try validate()
            editPoints = ProjectPlayerViewModel.editPoints(in: edit.project, trackID: analysis.trackID)
            for draft in drafts where draft.included {
                let range = try draft.range(in: analysis, frames: frames, milliseconds: milliseconds)
                let join = edit.map.remap(range.start)
                editPoints.removeAll { $0.time == join }
                editPoints.append(ProjectEditPoint(time: join, hasVideo: false, hasAudio: true,
                    markerTitle: "Pause \(draft.id + 1) edit"))
            }
            previewRequested = true
            generating = true
        } catch { show(error) }
    }

    private func focusGenerate() {
        Task { @MainActor in
            await Task.yield()
            keyboardFocus = .generate
            voiceOverFocus = .generate
        }
    }

    private func activateTimeline(_ slider: NSSlider) {
        guard candidate != nil, ready, let window = slider.window else { return }
        preview.scopeCuttingBoardKeyboardCommands(to: window)
        preview.scopeKeyboardCommands { [weak window, weak slider] in
            guard let window, let slider else { return false }
            return window.isKeyWindow && window.attachedSheet == nil &&
                (window.firstResponder === slider || slider.cell?.isAccessibilityFocused() == true)
        }
        window.makeFirstResponder(slider)
        slider.cell?.setAccessibilityFocused(true)
    }

    private func apply() {
        guard let candidate else { return }
        let completion = TrimPauseCompletion(map: candidate.map, pauseCount: drafts.filter(\.included).count,
            removedDuration: (mappedEdit ?? candidate).map.removedDuration)
        switch destination {
        case .clip(let commitClip):
            guard !applying else { return }
            applying = true
            Task { @MainActor in
                defer { applying = false }
                do {
                    try await commitClip(candidate)
                    applied(completion)
                    dismiss()
                } catch { show(error) }
            }
        case .track(let commitTrack):
            do {
                try commitTrack(mappedEdit ?? candidate)
                applied(completion)
                dismiss()
            } catch { show(error) }
        }
    }

    private func show(_ error: Error) {
        failure = TrackSilenceNotice(title: "Could Not Use Pause Edits", message: error.localizedDescription)
    }

    private func summary(_ edit: TrackSilenceEdit) -> String {
        let seconds = edit.map.removedDuration.seconds.formatted(.number.precision(.fractionLength(0...2)))
        let count = drafts.filter(\.included).count
        let pauseWord = count == 1 ? "pause" : "pauses"
        let secondWord = edit.map.removedDuration.seconds == 1 ? "second" : "seconds"
        if case .clip = destination {
            return "\(count) \(pauseWord) selected; \(seconds) \(secondWord) removed from this clip."
        }
        let tracks = edit.affectedTrackIDs.count
        let trackWord = tracks == 1 ? "track" : "tracks"
        return "\(count) \(pauseWord) selected; \(seconds) \(secondWord) removed from \(tracks) \(trackWord)."
    }
}

struct TrackPauseTimeRequest: Identifiable {
    let id = UUID()
    let draftID: Int
    let isIn: Bool
    let value: String
    let restoreFocus: () -> Void

    var title: String { "Pause \(draftID + 1) \(isIn ? "In" : "Out")" }
}

struct TrackPauseTimeEditor: View {
    let request: TrackPauseTimeRequest
    let frames: Bool
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value: String

    init(request: TrackPauseTimeRequest, frames: Bool, save: @escaping (String) -> Void) {
        self.request = request
        self.frames = frames
        self.save = save
        _value = State(initialValue: request.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title)
                .font(EditorTheme.dialogTitle)
                .accessibilityAddTraits(.isHeader)
            Form {
                TextField(frames ? "Frame" : "Timecode", text: $value)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(value); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(width: 360)
    }
}
