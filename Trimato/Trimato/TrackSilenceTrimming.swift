import AVFoundation
import Foundation

nonisolated enum TrackSilenceTrimError: LocalizedError {
    case noAudio, missingMedia(String), changedProject, noRetainedAudio, undoUnavailable
    var errorDescription: String? {
        switch self {
        case .noAudio: "Choose an audio track containing clips to trim."
        case .missingMedia(let name): "Relink the media for \(name), then find pauses again."
        case .changedProject: "The project changed. Find pauses again before applying these cuts."
        case .noRetainedAudio: "No audio would remain on this track. Lower Quiet level or keep some pauses."
        case .undoUnavailable: "Undo is unavailable. Reopen the project before trimming pauses."
        }
    }
}

/// Project-time intervals are shared by sound and picture; existing clip gaps are
/// never added to this map. Integer project times keep repeated cuts consistent.
nonisolated struct SilenceTimeMap: Sendable {
    let removed: [ProjectTimeRange]

    init(_ ranges: [ProjectTimeRange]) {
        var result: [ProjectTimeRange] = []
        for range in ranges.filter(\.isValid).sorted(by: { $0.start < $1.start }) {
            if let last = result.last, range.start <= last.end {
                result[result.count - 1].duration = max(last.end, range.end) - last.start
            } else { result.append(range) }
        }
        removed = result
    }

    var removedDuration: ProjectTime { removed.reduce(.zero) { $0 + $1.duration } }

    func remap(_ time: ProjectTime) -> ProjectTime {
        time - removed.reduce(.zero) { $0 + max(.zero, min(time, $1.end) - $1.start) }
    }

    func retained(in range: ProjectTimeRange) -> [ProjectTimeRange] {
        var cursor = range.start
        var result: [ProjectTimeRange] = []
        for cut in removed where cut.end > cursor && cut.start < range.end {
            let end = min(cut.start, range.end)
            if end > cursor { result.append(ProjectTimeRange(start: cursor, duration: end - cursor)) }
            cursor = max(cursor, cut.end)
        }
        if cursor < range.end { result.append(ProjectTimeRange(start: cursor, duration: range.end - cursor)) }
        return result
    }
}

nonisolated struct TrackSilenceAnalysis: Sendable {
    let project: TrimatoProject
    let trackID: UUID
    let pauses: [ProjectTimeRange]
    var selection: ProjectTimeRange? = nil
}

nonisolated enum TrackSilenceTrimmer {
    @concurrent
    static func analyze(project: TrimatoProject, trackID: UUID, urls: [UUID: URL],
                        selection: ProjectTimeRange?, settings: SilenceTrimSettings) async throws -> TrackSilenceAnalysis {
        guard let track = project.track(id: trackID), track.kind == .audio, !track.clips.isEmpty else {
            throw TrackSilenceTrimError.noAudio
        }
        var candidates: [ProjectTimeRange] = []
        var protected: [ProjectTimeRange] = []
        for clip in track.sortedClips where clip.visibleDuration.isPositive {
            try Task.checkCancellation()
            let start = max(clip.visibleTimelineStart, selection?.start ?? .zero)
            let end = min(clip.visibleTimelineEnd, selection?.end ?? track.end)
            let visible = ProjectTimeRange(start: clip.visibleTimelineStart, duration: clip.visibleDuration)
            guard end > start else { protected.append(visible); continue }
            let url: URL
            if let generator = project.asset(id: clip.assetID)?.generator {
                url = try await GeneratorRenderer.ensure(generator)
            } else if let resolved = urls[clip.assetID] { url = resolved }
            else { throw TrackSilenceTrimError.missingMedia(clip.displayName) }
            let timeline = ClipEditTimeline(sourceRanges: clip.segments.map { $0.sourceRange.cmTimeRange })
            let local = ProjectTimeRange(start: start - clip.timelineStart, duration: end - start)
            let removed: [ProjectTimeRange]
            do {
                let plan = try await ClipSilenceTrimmer.analyze(url: url, timeline: timeline,
                    selection: local.cmTimeRange, settings: settings, frameRate: 0)
                removed = plan.removedRanges.map {
                    ProjectTimeRange(start: clip.timelineStart + ProjectTime($0.start), duration: ProjectTime($0.duration))
                }
            } catch SilenceTrimError.entirelySilent {
                removed = [ProjectTimeRange(start: start, duration: end - start)]
            }
            candidates += removed
            protected += SilenceTimeMap(removed).retained(in: visible)
        }
        // An overlapping clip can contain speech during another clip's pause.
        let protection = SilenceTimeMap(protected)
        let quiet = SilenceTimeMap(candidates).removed.flatMap { protection.retained(in: $0) }
        let hasPicture = project.tracks.contains { $0.kind == .video && !$0.clips.isEmpty }
        let rate = hasPicture ? (project.format.frameRate ?? 30) : 0
        let aligned = quiet.compactMap { range -> ProjectTimeRange? in
            guard rate > 0 else { return range }
            let start = ProjectTime(seconds: ceil(range.start.seconds * rate) / rate)
            let end = ProjectTime(seconds: floor(range.end.seconds * rate) / rate)
            return end > start ? ProjectTimeRange(start: start, duration: end - start) : nil
        }
        return TrackSilenceAnalysis(project: project, trackID: trackID, pauses: SilenceTimeMap(aligned).removed, selection: selection)
    }
}

nonisolated enum TrackSilenceRippleScope: String, CaseIterable, Identifiable, Sendable {
    case linkedTracks = "Leave Alone"
    case wholeProject = "Adjust to Trim"
    var id: Self { self }
}

nonisolated struct TrackSilenceEdit: Sendable {
    let baseline: TrimatoProject
    let project: TrimatoProject
    let map: SilenceTimeMap
    let affectedTrackIDs: Set<UUID>
    let removedTransitionCount: Int
}

extension TrackSilenceAnalysis {
    func edit(including selected: Set<Int>, scope: TrackSilenceRippleScope, clipCuts: [UUID: [ProjectTimeRange]]? = nil) throws -> TrackSilenceEdit {
        let map = SilenceTimeMap(pauses.indices.filter(selected.contains).map { pauses[$0] })
        var affected: Set<UUID> = [trackID]
        if scope == .wholeProject {
            affected = Set(project.tracks.map(\.id))
        } else {
            if let clipCuts {
                for track in project.tracks where track.clips.contains(where: { clipCuts[$0.id] != nil }) {
                    affected.insert(track.id)
                }
            } else {
                if project.track(id: trackID)?.role == .primaryAudio,
                   let video = project.tracks.first(where: { $0.role == .primaryVideo }) {
                    affected.insert(video.id)
                }
                // Follow clip links in either direction, including clips on additional tracks.
                var previous: Set<UUID> = []
                while previous != affected {
                    previous = affected
                    let clips = project.tracks.filter { affected.contains($0.id) }.flatMap(\.clips)
                    let ids = Set(clips.map(\.id))
                    let linked = Set(clips.compactMap(\.linkedClipID))
                    for track in project.tracks where track.clips.contains(where: {
                        linked.contains($0.id) || $0.linkedClipID.map(ids.contains) == true
                    }) { affected.insert(track.id) }
                }
            }
        }
        var result = project
        for index in result.tracks.indices where affected.contains(result.tracks[index].id) {
            result.tracks[index].clips = result.tracks[index].clips.compactMap { clip in
                let localMap: SilenceTimeMap
                if let clipCuts, result.tracks[index].id == trackID || scope == .linkedTracks || clipCuts[clip.id] != nil {
                    localMap = SilenceTimeMap(clipCuts[clip.id] ?? [])
                } else {
                    localMap = map
                }
                let kept = localMap.retained(in: ProjectTimeRange(start: clip.timelineStart, duration: clip.duration))
                guard let first = kept.first else { return nil }
                let timeline = ClipEditTimeline(sourceRanges: clip.segments.map { $0.sourceRange.cmTimeRange })
                var updated = clip
                let ranges = kept.flatMap { interval in
                    timeline.sourceRanges(in: CMTimeRange(start: (interval.start - clip.timelineStart).cmTime,
                                                         duration: interval.duration.cmTime))
                }
                if ranges != clip.segments.map({ $0.sourceRange.cmTimeRange }) {
                    updated.segments = ranges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
                }
                updated.timelineStart = map.remap(first.start)
                return updated
            }
            result.tracks[index].captionCues = result.tracks[index].captionCues.compactMap { cue in
                var updated = cue
                updated.start = map.remap(cue.start)
                updated.end = map.remap(cue.end)
                return updated.end > updated.start ? updated : nil
            }
            result.tracks[index].markers = result.tracks[index].markers.map { marker in
                var updated = marker
                updated.time = map.remap(marker.time)
                return updated
            }
        }
        guard result.track(id: trackID)?.clips.contains(where: { $0.visibleDuration.isPositive }) == true else {
            throw TrackSilenceTrimError.noRetainedAudio
        }
        let remainingIDs = Set(result.tracks.flatMap(\.clips).map(\.id))
        for index in result.tracks.indices {
            for clipIndex in result.tracks[index].clips.indices {
                if let linked = result.tracks[index].clips[clipIndex].linkedClipID, !remainingIDs.contains(linked) {
                    result.tracks[index].clips[clipIndex].linkedClipID = nil
                }
            }
        }
        let affectedClipIDs = Set(project.tracks.filter { affected.contains($0.id) }.flatMap(\.clips).map(\.id))
        result.cutaways = result.cutaways.compactMap { cutaway in
            guard affectedClipIDs.contains(cutaway.id) else { return cutaway }
            guard let clip = result.timelineClip(id: cutaway.id) else { return nil }
            var updated = cutaway
            updated.start = clip.timelineStart
            updated.segments = clip.segments
            return updated
        }
        let invalid = result.transitions.filter { transition in
            guard affected.contains(transition.trackID) else { return false }
            guard let track = result.track(id: transition.trackID) else { return true }
            do { try result.validateTransition(transition, on: track); return false }
            catch { return true }
        }
        let invalidIDs = Set(invalid.map(\.id))
        let invalidBundles = Set(invalid.compactMap(\.bundleID))
        result.transitions.removeAll {
            invalidIDs.contains($0.id) || $0.bundleID.map(invalidBundles.contains) == true
        }
        if scope == .wholeProject { result.targetDuration = result.targetDuration.map(map.remap) }
        result.synchronizeTracksToLegacyTimeline()
		if let captions = project.captionTrack {
			if affected.contains(captions.id) {
				let live = Set(result.captionTrack?.captionCues.map(\.id) ?? [])
				result.captionConnections = result.captionConnections.filter { live.contains($0.key) }
			} else {
				result.followCaptionEdits(from: project)
			}
		}
        return TrackSilenceEdit(baseline: project, project: result, map: map, affectedTrackIDs: affected,
            removedTransitionCount: project.transitions.count - result.transitions.count)
    }
}
