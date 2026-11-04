import AVFoundation

/// Board time runs continuously, while each member retains its original project time.
@MainActor
struct ClipsCuttingBoard {
    struct Member {
        let clip: TimelineClip
        let start: ProjectTime
        var end: ProjectTime { start + clip.visibleDuration }
    }

    let project: TrimatoProject
    let track: TimelineTrack
    let members: [Member]

    init(project: TrimatoProject, trackID: UUID, ids: Set<UUID>) throws {
        guard let track = project.track(id: trackID) else { throw ProjectTimelineError.trackNotFound }
        self.project = project
        self.track = track
        var start = ProjectTime.zero
        members = track.sortedClips.filter { ids.contains($0.id) && $0.visibleDuration.isPositive }.map { clip in
            defer { start = start + clip.visibleDuration }
            return Member(clip: clip, start: start)
        }
        guard !members.isEmpty else { throw ProjectTimelineError.clipNotFound }
    }

    private func accompanies(_ clip: TimelineClip, on source: TimelineTrack, member: Member) -> Bool {
        guard (track.kind == .video && source.kind == .audio) || (track.kind == .audio && source.kind == .video) else { return false }
        if clip.linkedClipID == member.clip.id || member.clip.linkedClipID == clip.id { return true }
        let primaryPair = (source.role == .primaryAudio && track.role == .primaryVideo) ||
            (source.role == .primaryVideo && track.role == .primaryAudio)
        return primaryPair && !clip.isIndependentAudio && !member.clip.isIndependentAudio &&
            clip.linkedClipID == nil && member.clip.linkedClipID == nil
    }

    func preview() -> TrimatoProject {
        var result = project
        var selected = track
        selected.isMuted = false
        selected.clips = members.map {
            var clip = $0.clip
            clip.segments = clip.visibleSegments
            clip.timelineStart = $0.start
            return clip
        }
        selected.markers = []
        result.tracks = [selected]
        for source in project.tracks where (track.kind == .video && source.kind == .audio) ||
            (track.kind == .audio && source.kind == .video) {
            var companion = source
            var used: Set<UUID> = []
            companion.clips = members.flatMap { member in
                source.sortedClips.compactMap { clip in
                    guard accompanies(clip, on: source, member: member) else { return nil }
                    let start = max(clip.visibleTimelineStart, member.clip.visibleTimelineStart)
                    let end = min(clip.visibleTimelineEnd, member.clip.visibleTimelineEnd)
                    guard start < end else { return nil }
                    let timeline = ClipEditTimeline(sourceRanges: clip.segments.map { $0.sourceRange.cmTimeRange })
                    var part = clip
                    part.segments = timeline.sourceRanges(in: CMTimeRange(start: (start - clip.timelineStart).cmTime,
                        duration: (end - start).cmTime)).map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
                    if !used.insert(clip.id).inserted { part.id = UUID() }
                    part.timelineStart = member.start + (start - member.clip.visibleTimelineStart)
                    return part
                }
            }
            companion.markers = []
            if !companion.clips.isEmpty { result.tracks.append(companion) }
        }
        result.cutaways = []
        result.targetDuration = nil
        result.transitions = project.transitions.filter { transition in
            guard let previewTrack = result.track(id: transition.trackID) else { return false }
            return (try? result.validateTransition(transition, on: previewTrack)) != nil
        }
        result.synchronizeTracksToLegacyTimeline()
        return result
    }

    func findPauses(urls: [UUID: URL], selection: ProjectTimeRange?, settings: SilenceTrimSettings) async throws -> TrackSilenceAnalysis {
        let audition = preview()
        let audioTracks = audition.tracks.filter { $0.kind == .audio && !$0.clips.isEmpty }
        guard !audioTracks.isEmpty else { throw TrackSilenceTrimError.noAudio }
        var quiet: [ProjectTimeRange] = []
        var protected: [ProjectTimeRange] = []
        for audio in audioTracks {
            let analysis = try await TrackSilenceTrimmer.analyze(project: audition, trackID: audio.id,
                urls: urls, selection: selection, settings: settings)
            quiet += analysis.pauses
            let silences = SilenceTimeMap(analysis.pauses)
            protected += audio.clips.flatMap {
                silences.retained(in: ProjectTimeRange(start: $0.visibleTimelineStart, duration: $0.visibleDuration))
            }
        }
        let speech = SilenceTimeMap(protected)
        return TrackSilenceAnalysis(project: audition, trackID: track.id,
            pauses: SilenceTimeMap(quiet).removed.flatMap { speech.retained(in: $0) }, selection: selection)
    }

    func projectEdit(for boardCuts: SilenceTimeMap, scope: TrackSilenceRippleScope) throws -> TrackSilenceEdit {
        var clipCuts: [UUID: [ProjectTimeRange]] = [:]
        var cuts: [ProjectTimeRange] = []
        for member in members {
            let local = boardCuts.removed.compactMap { cut -> ProjectTimeRange? in
                let start = max(member.start, cut.start)
                let end = min(member.end, cut.end)
                guard start < end else { return nil }
                return ProjectTimeRange(start: member.clip.visibleTimelineStart + (start - member.start), duration: end - start)
            }
            cuts += local
            clipCuts[member.clip.id] = local
            for source in project.tracks where source.id != track.id {
                for clip in source.clips where accompanies(clip, on: source, member: member) &&
                    clip.visibleTimelineEnd > member.clip.visibleTimelineStart && clip.visibleTimelineStart < member.clip.visibleTimelineEnd {
                    clipCuts[clip.id, default: []] += local
                }
            }
        }
        let analysis = TrackSilenceAnalysis(project: project, trackID: track.id, pauses: cuts)
        return try analysis.edit(including: Set(cuts.indices), scope: scope, clipCuts: clipCuts)
    }
}
