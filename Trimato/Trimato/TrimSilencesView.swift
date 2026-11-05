import AVFoundation
import SwiftUI

struct TrimSilencesView: View {
    @ObservedObject var viewModel: VideoPlayerViewModel
    let undoManager: UndoManager?
    let applied: (TrimPauseCompletion) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeTrimWindow) private var closeWindow
    @Environment(\.trimReviewContextChanged) private var contextChanged
    @State private var settings = SilenceTrimSettings()
    @State private var markedOnly = false
    @State private var search: Task<Void, Never>?
    @State private var result: ClipPauseReview?
    @State private var failure: TrackSilenceNotice?

    var body: some View {
        VStack(spacing: 0) {
            if let review = result {
                TrackPauseResultsView(analysis: review.analysis, validate: { try review.validate(viewModel) },
                    mediaURLs: { review.mediaURLs }, destination: .clip { edit in
                        try await review.apply(edit, to: viewModel, undoManager: undoManager)
                    }, cancel: { result = nil }, applied: applied)
            } else {
                settingsContent
            }
        }
        .onAppear {
            viewModel.player.pause()
            markedOnly = viewModel.inMarker != nil && viewModel.outMarker != nil
        }
        .sheet(item: $failure) { TrackSilenceNoticeView(notice: $0) }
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
            Text("Trim Silences").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            Form {
                Toggle("Only between In and Out", isOn: $markedOnly)
                    .disabled(viewModel.inMarker == nil || viewModel.outMarker == nil)
                SilenceTrimSettingsControls(settings: $settings)
            }.formStyle(.columns).disabled(search != nil)
            if search != nil {
                ProgressView("Finding pauses…")
                Button("Cancel Search", action: cancelSearch)
            }
            HStack {
                Spacer()
                Button("Cancel") { cancelSearch(); if let closeWindow { closeWindow() } else { dismiss() } }.keyboardShortcut(.cancelAction)
                Button("Find Pauses", action: analyze).keyboardShortcut(.defaultAction).disabled(search != nil)
                ContextualHelpButton(topic: .trimSilences)
            }
        }
        .padding(EditorTheme.dialogPadding)
        .frame(minWidth: 640, idealWidth: 720)
    }

    private func cancelSearch() {
        search?.cancel()
        search = nil
    }

    private func analyze() {
        search = Task { @MainActor in
            do {
                let review = try await ClipPauseReview.find(in: viewModel, markedOnly: markedOnly, settings: settings)
                try Task.checkCancellation()
                try review.validate(viewModel)
                result = review
                search = nil
            } catch {
                guard !Task.isCancelled else { return }
                failure = TrackSilenceNotice(title: "Could Not Find Pauses", message: error.localizedDescription)
                search = nil
            }
        }
    }
}

// The review player uses an isolated timeline containing only the edited clip.
struct ClipPauseReview: Identifiable {
    let id = UUID()
    let analysis: TrackSilenceAnalysis
    let mediaURLs: [UUID: URL]
    let generation: UUID
    let baseline: ClipEditTimeline
    let playbackAsset: AVAsset

    static func find(in model: VideoPlayerViewModel, markedOnly: Bool, settings: SilenceTrimSettings) async throws -> Self {
        let generation = model.silenceEditGeneration
        let (url, timeline, selection, asset) = try model.silenceTrimInput(markedOnly: markedOnly)
        let frameRate = model.silenceTrimFrameRate
        let plan = try await ClipSilenceTrimmer.analyze(url: url, timeline: timeline, selection: selection,
            settings: settings, frameRate: frameRate)
        let duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let size = try await video?.load(.naturalSize)
        let transform = try await video?.load(.preferredTransform)
        let displayed = size.map { $0.applying(transform ?? .identity) }
        let segments = timeline.sourceRanges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
        let media = MediaAssetRecord(name: url.lastPathComponent, originalPath: url.path, duration: ProjectTime(duration),
            naturalWidth: displayed.map { Int(abs($0.width.rounded())) }, naturalHeight: displayed.map { Int(abs($0.height.rounded())) },
            frameRate: frameRate > 0 ? frameRate : nil, hasAudio: true, sourceEdit: segments)
        var project = TrimatoProject()
        project.media = [media]
        _ = try project.append(asset: media)
        guard let track = project.tracks.first(where: { $0.kind == .audio && !$0.clips.isEmpty }) else {
            throw SilenceTrimError.noAudio
        }
        let analysis = TrackSilenceAnalysis(project: project, trackID: track.id,
            pauses: plan.removedRanges.reversed().map { ProjectTimeRange($0) }, selection: ProjectTimeRange(selection))
        let playbackURL = (asset as? AVURLAsset)?.url ?? url
        return Self(analysis: analysis, mediaURLs: [media.id: playbackURL], generation: generation,
            baseline: timeline, playbackAsset: asset)
    }

    func validate(_ model: VideoPlayerViewModel) throws {
        guard model.canTrimSilences, model.silenceEditGeneration == generation,
              model.editTimeline == baseline else { throw SilenceTrimError.changedClip }
    }

    func apply(_ edit: TrackSilenceEdit, to model: VideoPlayerViewModel, undoManager: UndoManager?) async throws {
        try validate(model)
        guard let clip = edit.project.track(id: analysis.trackID)?.clips.first else { throw SilenceTrimError.entirelySilent }
        let ranges = clip.segments.map { $0.sourceRange.cmTimeRange }
        let plan = SilenceTrimPlan(sourceRanges: ranges, removedCount: edit.map.removed.count,
            removedSeconds: edit.map.removedDuration.seconds, removedRanges: edit.map.removed.map(\.cmTimeRange))
        let playback = try await EditedCompositionBuilder.playbackAsset(asset: playbackAsset, sourceRanges: ranges,
            includeVideo: model.hasVideo)
        try validate(model)
        try model.applySilenceTrim(plan, previewAsset: playback, expectedTimeline: baseline, undoManager: undoManager)
    }
}
