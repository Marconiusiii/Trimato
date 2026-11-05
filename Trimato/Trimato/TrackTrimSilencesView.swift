import SwiftUI

struct TrackTrimSilencesView: View {
    let controller: ProjectController
    let trackID: UUID
    let markedRange: ProjectTimeRange?
    var selectedIDs: Set<UUID>? = nil
    let applied: (TrimPauseCompletion) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeTrimWindow) private var closeWindow
    @Environment(\.trimReviewContextChanged) private var contextChanged
    @State private var settings = SilenceTrimSettings()
    @State private var markedOnly = false
    @State private var scope = TrackSilenceRippleScope.linkedTracks
    @State private var result: SearchResult?
    @State private var failure: TrackSilenceNotice?
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var busy = false

    private struct SearchResult: Identifiable {
        let id = UUID()
        let board: ClipsCuttingBoard?
        let analysis: TrackSilenceAnalysis
    }

    var body: some View {
        VStack(spacing: 0) {
            if let result {
                if let board = result.board {
                    TrackPauseResultsView(analysis: result.analysis, scope: scope, validate: {
                        guard controller.project == board.project else { throw TrackSilenceTrimError.changedProject }
                    }, mediaURLs: controller.resolvedMediaURLs, destination: .track(controller.applyClipsSilenceTrim),
                    projectEdit: { try board.projectEdit(for: $0.map, scope: scope) },
                    cancel: { self.result = nil }, applied: applied)
                } else {
                    TrackPauseResultsView(controller: controller, analysis: result.analysis, scope: scope,
                        cancel: { self.result = nil }, applied: applied)
                }
            } else {
                settingsContent
            }
        }
        .sheet(item: $failure) { notice in TrackSilenceNoticeView(notice: notice) }
        .onAppear { markedOnly = markedRange != nil }
        .onChange(of: result?.id) {
            Task { @MainActor in
                await Task.yield()
                contextChanged()
            }
        }
        .onDisappear { cancelSearch() }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(selectedIDs == nil ? "Trim Track Silences" : "Trim Silences").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            Form {
                Toggle("Only between In and Out", isOn: $markedOnly).disabled(markedRange == nil)
                SilenceTrimSettingsControls(settings: $settings)
                Picker("Other Tracks", selection: $scope) {
                    ForEach(TrackSilenceRippleScope.allCases) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.columns).disabled(busy)
            if busy {
                ProgressView("Finding pauses…")
                Button("Cancel Search", action: cancelSearch)
            }
            HStack(spacing: EditorTheme.actionSpacing) {
                Spacer()
                Button("Cancel") { cancelSearch(); if let closeWindow { closeWindow() } else { dismiss() } }.keyboardShortcut(.cancelAction)
                Button("Find Pauses", action: analyze).keyboardShortcut(.defaultAction).disabled(busy)
                ContextualHelpButton(topic: .trimSilences)
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 640, idealWidth: 720)
    }

    private func cancelSearch() {
        generation = UUID()
        task?.cancel(); task = nil; busy = false
    }

    private func analyze() {
        cancelSearch()
        let token = generation
        let project = controller.project
        let urls = controller.resolvedMediaURLs()
        let selection = markedOnly ? markedRange : nil
        let settings = settings
        busy = true
        task = Task { @MainActor in
            do {
                let board = try selectedIDs.map { try ClipsCuttingBoard(project: project, trackID: trackID, ids: $0) }
                let analysis: TrackSilenceAnalysis
                if let board {
                    analysis = try await board.findPauses(urls: urls, selection: selection, settings: settings)
                } else {
                    analysis = try await TrackSilenceTrimmer.analyze(project: project, trackID: trackID,
                        urls: urls, selection: selection, settings: settings)
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                guard controller.project == project else { throw TrackSilenceTrimError.changedProject }
                busy = false; task = nil
                result = SearchResult(board: board, analysis: analysis)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                busy = false; task = nil
                failure = TrackSilenceNotice(title: "Could Not Find Pauses", message: error.localizedDescription)
            }
        }
    }
}

struct TrackSilenceNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct TrackSilenceNoticeView: View {
    let notice: TrackSilenceNotice
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(notice.title).font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            Text(notice.message).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Back") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(width: 460)
    }
}
