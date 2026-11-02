import Foundation

nonisolated struct TrackPauseDraft: Identifiable, Equatable {
    let id: Int
    let original: ProjectTimeRange
    var included = true
    var inText: String
    var outText: String

    init(id: Int, range: ProjectTimeRange, project: TrimatoProject, frames: Bool, milliseconds: Bool) {
        self.id = id
        original = range
        inText = Self.input(range.start, project: project, frames: frames, milliseconds: milliseconds).initialText
        outText = Self.input(range.end, project: project, frames: frames, milliseconds: milliseconds).initialText
    }

    static func input(_ time: ProjectTime, project: TrimatoProject, frames: Bool, milliseconds: Bool) -> JumpToTimeInput {
        JumpToTimeInput(position: time.seconds, duration: project.duration.seconds,
            frameRate: project.format.frameRate ?? 30, frames: frames, milliseconds: milliseconds)
    }

    func range(in analysis: TrackSilenceAnalysis, frames: Bool, milliseconds: Bool) throws -> ProjectTimeRange {
        func parse(_ text: String, original: ProjectTime, field: String) throws -> ProjectTime {
            let input = Self.input(original, project: analysis.project, frames: frames, milliseconds: milliseconds)
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == input.initialText { return original }
            do {
                var seconds = try input.destination(for: text)
                if analysis.project.tracks.contains(where: { $0.kind == .video && !$0.clips.isEmpty }) {
                    let rate = input.rate
                    seconds = (seconds * rate).rounded() / rate
                }
                return ProjectTime(seconds: seconds)
            } catch {
                throw JumpToTimeError(message: "Pause \(id + 1) \(field): \(error.localizedDescription)")
            }
        }
        let start = try parse(inText, original: original.start, field: "In")
        let end = try parse(outText, original: original.end, field: "Out")
        guard start < end else {
            throw JumpToTimeError(message: "Pause \(id + 1): In must be earlier than Out.")
        }
        let coverage = analysis.reviewedAudioRanges
        guard let bounds = coverage.first(where: { $0.start <= original.start && $0.end >= original.end }),
              start >= bounds.start, end <= bounds.end else {
            throw JumpToTimeError(message: "Pause \(id + 1): Keep In and Out within the audio searched, without crossing a gap between clips.")
        }
        return ProjectTimeRange(start: start, duration: end - start)
    }
}

extension TrackSilenceAnalysis {
    var reviewedAudioRanges: [ProjectTimeRange] {
        let ranges = project.track(id: trackID)?.clips.compactMap { clip -> ProjectTimeRange? in
            let start = max(clip.visibleTimelineStart, selection?.start ?? .zero)
            let end = min(clip.visibleTimelineEnd, selection?.end ?? project.duration)
            return end > start ? ProjectTimeRange(start: start, duration: end - start) : nil
        } ?? []
        return SilenceTimeMap(ranges).removed
    }

    func reviewed(_ drafts: [TrackPauseDraft], frames: Bool, milliseconds: Bool) throws -> TrackSilenceAnalysis {
        let cuts = try drafts.filter(\.included).map { draft in
            (draft.id, try draft.range(in: self, frames: frames, milliseconds: milliseconds))
        }.sorted { $0.1.start < $1.1.start }
        for (first, second) in zip(cuts, cuts.dropFirst()) where first.1.end > second.1.start {
            throw JumpToTimeError(message: "Pauses \(first.0 + 1) and \(second.0 + 1) overlap. Adjust their In and Out points or uncheck one pause.")
        }
        return TrackSilenceAnalysis(project: project, trackID: trackID, pauses: cuts.map(\.1), selection: selection)
    }
}
