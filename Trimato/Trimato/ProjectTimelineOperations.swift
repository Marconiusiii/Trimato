import Foundation

enum ProjectTimelineError: LocalizedError, Equatable {
    case emptyIncomingClip
    case invalidPlayhead
    case clipNotFound
    case cannotSplitAtBoundary
    case cutawayDoesNotFit
    case cutawayOverlap
    case invalidName
    case duplicateName
    case audioOnlyCutaway
    case trackNotFound
    case protectedPrimaryTrack
    case incompatibleTrackKind
    case sourceAssetNotFound
    case unsupportedPlacement
    case cannotTrimAtPlayhead
    case absolutePositioningRequiresAdditionalTrack
    case clipPositionOverlap(String)
    case clipPositionHasTransition
    case clipNudgeBeforeTimeline
    case transitionNotAvailable(String)

    var errorDescription: String? {
        switch self {
        case .emptyIncomingClip: "The edited clip does not contain any media."
        case .invalidPlayhead: "The timeline playhead is outside the project."
        case .clipNotFound: "The selected timeline clip is no longer available."
        case .cannotSplitAtBoundary: "Move the playhead inside a clip before splitting it."
        case .cutawayDoesNotFit: "The cutaway extends beyond the end of the project."
        case .cutawayOverlap: "Another cutaway already occupies that position."
        case .invalidName: "Enter a name for the timeline clip."
        case .duplicateName: "Choose a name that is not already used in the timeline."
        case .audioOnlyCutaway: "Insert on Top requires a clip with video. Add this audio clip to the primary timeline instead."
        case .trackNotFound: "The selected track is no longer available."
        case .protectedPrimaryTrack: "The primary track cannot be deleted."
        case .incompatibleTrackKind: "Copy or move video clips to video tracks and audio clips to audio tracks."
        case .sourceAssetNotFound: "The source clip is no longer available in this project. Reopen it from Project Sources and try again."
        case .unsupportedPlacement: "This placement is not available for the selected track."
        case .cannotTrimAtPlayhead: "Move the project playhead inside the focused timeline clip before trimming its end."
        case .absolutePositioningRequiresAdditionalTrack: "Absolute positioning requires an additional video or audio track with Magnetic turned off."
        case .clipPositionOverlap(let trackName): "That position would overlap another clip on the \(trackName) track."
        case .clipPositionHasTransition: "Remove the clip's transition before changing its absolute position."
        case .clipNudgeBeforeTimeline: "The clip cannot be nudged before the start of the timeline."
        case .transitionNotAvailable(let message): message
        }
    }
}

nonisolated enum TimelineClipPositionEdge: Equatable, Sendable {
    case head
    case tail
}

extension TrimatoProject {
    func sourceAssetTimelineUseCount(_ assetID: UUID) -> Int {
        let primaryIDs = primaryTimeline.filter { $0.assetID == assetID }.map(\.id)
        let cutawayIDs = cutaways.filter { $0.assetID == assetID }.map(\.id)
        let trackIDs = tracks.flatMap(\.clips).filter { $0.assetID == assetID }.map(\.id)
        return Set(primaryIDs + cutawayIDs + trackIDs).count
    }

    mutating func removeSourceAsset(_ assetID: UUID) {
        guard media.contains(where: { $0.id == assetID }) else { return }

        let primaryClipIDs = primaryTimeline.filter { $0.assetID == assetID }.map(\.id)
        let cutawayClipIDs = cutaways.filter { $0.assetID == assetID }.map(\.id)
        let trackClipIDs = tracks.flatMap(\.clips).filter { $0.assetID == assetID }.map(\.id)
        let removedClipIDs = Set(primaryClipIDs + cutawayClipIDs + trackClipIDs)
        let additionalClipIDs = tracks
            .filter { $0.role == .additional }
            .flatMap(\.clips)
            .filter { $0.assetID == assetID }
            .map(\.id)

        for clipID in additionalClipIDs {
            try? removeTrackClip(id: clipID)
        }
        primaryTimeline.removeAll { $0.assetID == assetID }
        cutaways.removeAll { $0.assetID == assetID }
        transitions.removeAll {
            $0.leadingClipID.map(removedClipIDs.contains) == true ||
                $0.trailingClipID.map(removedClipIDs.contains) == true
        }
        for trackIndex in tracks.indices {
            for clipIndex in tracks[trackIndex].clips.indices where
                tracks[trackIndex].clips[clipIndex].linkedClipID.map(removedClipIDs.contains) == true {
                tracks[trackIndex].clips[clipIndex].linkedClipID = nil
            }
        }
        for index in tracks.indices {
            tracks[index].clips.removeAll { removedClipIDs.contains($0.id) }
        }
        synchronizeLegacyTimelineToTracks()
        for folderIndex in folders.indices {
            folders[folderIndex].assetIDs.removeAll { $0 == assetID }
        }
        media.removeAll { $0.id == assetID }
    }

    mutating func ensureTrackModel() {
        guard tracks.isEmpty else { return }
        tracks = Self.migratedTracks(
            primaryTimeline: &primaryTimeline,
            cutaways: cutaways,
            media: media
        )
    }

    @discardableResult
    mutating func createTrack(kind: TimelineTrackKind, name requestedName: String? = nil) -> UUID {
        ensureTrackModel()
        let base = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix: String
        switch kind {
        case .video: prefix = "Video"
        case .audio: prefix = "Audio"
        case .captions: prefix = "Captions"
        case .markers: prefix = "Markers"
        }
        let existing = tracks.filter { $0.kind == kind }.count
        let name = (base?.isEmpty == false ? base! : "\(prefix) \(existing + 1)")
        let track = TimelineTrack(name: name, kind: kind)
        tracks.append(track)
        return track.id
    }

    private func validateAbsolutePlacement(_ clip: TimelineClip, on track: TimelineTrack, excluding excluded: Set<UUID> = []) throws {
        guard clip.timelineStart >= .zero else { throw ProjectTimelineError.clipNudgeBeforeTimeline }
        guard !track.clips.contains(where: {
            $0.id != clip.id && !excluded.contains($0.id) &&
                max($0.visibleTimelineStart, clip.visibleTimelineStart) < min($0.visibleTimelineEnd, clip.visibleTimelineEnd)
        }) else { throw ProjectTimelineError.clipPositionOverlap(track.name) }
    }

    mutating func setTrackMagnetic(id: UUID, enabled: Bool) throws {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { throw ProjectTimelineError.trackNotFound }
        guard tracks[index].role == .additional, tracks[index].kind != .captions, tracks[index].kind != .markers else {
            throw ProjectTimelineError.protectedPrimaryTrack
        }
        guard tracks[index].magnetic != enabled else { return }
        var candidate = self
        let oldTracks = tracks
        candidate.tracks[index].magnetic = enabled
        if enabled {
            var cursor = ProjectTime.zero
            candidate.tracks[index].clips = tracks[index].sortedClips.map { clip in
                var placed = clip
                placed.timelineStart = cursor
                cursor = cursor + clip.duration
                return placed
            }
            try candidate.finishTrackPositionChanges(from: oldTracks, movingVideo: tracks[index].kind == .video)
        }
        self = candidate
    }

    mutating func renameTrack(id: UUID, to requestedName: String) throws {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.trackNotFound
        }
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ProjectTimelineError.invalidName }
        guard !tracks.contains(where: {
            $0.id != id && $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { throw ProjectTimelineError.duplicateName }
        tracks[index].name = name
    }

    mutating func moveTrack(id: UUID, by offset: Int) throws {
        guard let track = track(id: id) else {
            throw ProjectTimelineError.trackNotFound
        }
        guard track.role == .additional else { return }
        var slots = tracks.indices.filter { tracks[$0].kind == track.kind && tracks[$0].role == .additional }
        if track.kind == .video { slots.reverse() }
        guard let source = slots.firstIndex(where: { tracks[$0].id == id }) else { return }
        let destination = min(max(source + offset, 0), slots.count - 1)
        guard source != destination else { return }
        var ordered = slots.map { tracks[$0] }
        let moved = ordered.remove(at: source)
        ordered.insert(moved, at: destination)
        for (slot, value) in zip(slots, ordered) { tracks[slot] = value }
    }

    func canMoveTrack(id: UUID, by offset: Int) -> Bool {
        guard let track = track(id: id), track.role == .additional else { return false }
        let peers = orderedTimelineTracks.filter { $0.kind == track.kind && $0.role == .additional }
        guard let source = peers.firstIndex(where: { $0.id == id }) else { return false }
        return offset != 0 && peers.indices.contains(source + offset)
    }

    mutating func removeTrack(id: UUID) throws {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.trackNotFound
        }
        guard tracks[index].role == .additional else {
            throw ProjectTimelineError.protectedPrimaryTrack
        }
        let clipIDs = Set(tracks[index].clips.map(\.id))
        transitions.removeAll {
            $0.trackID == id ||
                $0.leadingClipID.map(clipIDs.contains) == true ||
                $0.trailingClipID.map(clipIDs.contains) == true
        }
        tracks.remove(at: index)
    }

    @discardableResult
    mutating func append(
        asset: MediaAssetRecord,
        segments: [SourceSegment]? = nil,
        toTrack trackID: UUID
    ) throws -> UUID {
        ensureTrackModel()
        guard let index = tracks.firstIndex(where: { $0.id == trackID }) else {
            throw ProjectTimelineError.trackNotFound
        }
        guard (tracks[index].kind == .video && asset.hasVideo) ||
                (tracks[index].kind == .audio && asset.hasAudio) else {
            throw ProjectTimelineError.incompatibleTrackKind
        }
        if tracks[index].role == .primaryVideo {
            return try append(asset: asset, segments: segments)
        }
        var clip = try makeTimelineClip(asset: asset, segments: segments)
        clip.isIndependentAudio = tracks[index].role == .primaryAudio
        clip.timelineStart = tracks[index].end
        if tracks[index].kind == .audio, asset.hasVideo { clip.name = "\(clip.displayName) Audio" }
        tracks[index].clips.append(clip)
        if tracks[index].kind == .video { resolveAutomaticFormat(from: asset) }
        return clip.id
    }

    @discardableResult
    mutating func insert(
        asset: MediaAssetRecord,
        segments: [SourceSegment]? = nil,
        at playhead: ProjectTime,
        onTrack trackID: UUID
    ) throws -> UUID {
        ensureTrackModel()
        guard let trackIndex = tracks.firstIndex(where: { $0.id == trackID }) else {
            throw ProjectTimelineError.trackNotFound
        }
        guard (tracks[trackIndex].kind == .video && asset.hasVideo) ||
                (tracks[trackIndex].kind == .audio && asset.hasAudio) else {
            throw ProjectTimelineError.incompatibleTrackKind
        }
        if tracks[trackIndex].role == .primaryVideo {
            return try insert(asset: asset, segments: segments, at: playhead)
        }
        guard playhead >= .zero, playhead <= duration else { throw ProjectTimelineError.invalidPlayhead }
        var incoming = try makeTimelineClip(asset: asset, segments: segments)
        incoming.timelineStart = playhead
        incoming.isIndependentAudio = tracks[trackIndex].role == .primaryAudio
        if tracks[trackIndex].kind == .audio, asset.hasVideo { incoming.name = "\(incoming.displayName) Audio" }
        if !tracks[trackIndex].isMagnetic {
            try validateAbsolutePlacement(incoming, on: tracks[trackIndex])
            tracks[trackIndex].clips.append(incoming)
            if tracks[trackIndex].kind == .video { resolveAutomaticFormat(from: asset) }
            return incoming.id
        }
        incoming.timelineStart = min(playhead, tracks[trackIndex].end)
        if let containingIndex = tracks[trackIndex].clips.firstIndex(where: {
            playhead > $0.timelineStart && playhead < $0.timelineEnd
        }) {
            let original = tracks[trackIndex].clips[containingIndex]
            let halves = try split(original, at: playhead - original.timelineStart)
            var left = halves.0
            var right = halves.1
            left.timelineStart = original.timelineStart
            right.timelineStart = playhead + incoming.duration
            tracks[trackIndex].clips.replaceSubrange(containingIndex...containingIndex, with: [left, incoming, right])
            for index in tracks[trackIndex].clips.indices where
                index > containingIndex + 2 && tracks[trackIndex].clips[index].timelineStart >= original.timelineEnd {
                tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart + incoming.duration
            }
            if tracks[trackIndex].kind == .video { resolveAutomaticFormat(from: asset) }
            return incoming.id
        }
        let shift = incoming.duration
        for index in tracks[trackIndex].clips.indices where tracks[trackIndex].clips[index].timelineStart >= playhead {
            tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart + shift
        }
        tracks[trackIndex].clips.append(incoming)
        tracks[trackIndex].clips.sort { $0.timelineStart < $1.timelineStart }
        shiftTransitions(onTrack: trackID, atOrAfter: playhead, by: shift)
        if tracks[trackIndex].kind == .video { resolveAutomaticFormat(from: asset) }
        return incoming.id
    }

    @discardableResult
    mutating func replaceRemainder(
        with asset: MediaAssetRecord,
        segments: [SourceSegment]? = nil,
        at playhead: ProjectTime,
        onTrack trackID: UUID
    ) throws -> UUID {
        ensureTrackModel()
        guard let trackIndex = tracks.firstIndex(where: { $0.id == trackID }) else {
            throw ProjectTimelineError.trackNotFound
        }
        guard (tracks[trackIndex].kind == .video && asset.hasVideo) ||
                (tracks[trackIndex].kind == .audio && asset.hasAudio) else {
            throw ProjectTimelineError.incompatibleTrackKind
        }
        if tracks[trackIndex].role == .primaryVideo {
            return try replaceClipRemainder(with: asset, segments: segments, at: playhead)
        }
        guard playhead >= .zero, playhead <= duration else { throw ProjectTimelineError.invalidPlayhead }
        var incoming = try makeTimelineClip(asset: asset, segments: segments)
        incoming.timelineStart = playhead
        incoming.isIndependentAudio = tracks[trackIndex].role == .primaryAudio
        if tracks[trackIndex].kind == .audio, asset.hasVideo { incoming.name = "\(incoming.displayName) Audio" }
        if let containingIndex = tracks[trackIndex].clips.firstIndex(where: {
            playhead >= $0.timelineStart && playhead < $0.timelineEnd
        }) {
            let original = tracks[trackIndex].clips[containingIndex]
            let remainder = original.timelineEnd - playhead
            if !tracks[trackIndex].isMagnetic {
                try validateAbsolutePlacement(incoming, on: tracks[trackIndex], excluding: [original.id])
            }
            let followingIDs = Set(tracks[trackIndex].clips.filter { $0.id != original.id && $0.timelineStart >= original.timelineEnd }.map(\.id))
            var replacement: [TimelineClip] = [incoming]
            if playhead > original.timelineStart {
                var left = try split(original, at: playhead - original.timelineStart).0
                left.timelineStart = original.timelineStart
                replacement.insert(left, at: 0)
            }
            tracks[trackIndex].clips.replaceSubrange(containingIndex...containingIndex, with: replacement)
            let difference = incoming.duration - remainder
            for index in tracks[trackIndex].clips.indices where tracks[trackIndex].isMagnetic && followingIDs.contains(tracks[trackIndex].clips[index].id) {
                tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart + difference
            }
        } else {
            return try insert(asset: asset, segments: segments, at: playhead, onTrack: trackID)
        }
        if tracks[trackIndex].kind == .video { resolveAutomaticFormat(from: asset) }
        return incoming.id
    }

    mutating func updateAudioSettings(clipID: UUID, settings: AudioClipSettings) throws {
        for trackIndex in tracks.indices where tracks[trackIndex].kind == .audio {
            if let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == clipID }) {
                tracks[trackIndex].clips[clipIndex].audioSettings = settings
                return
            }
        }
        throw ProjectTimelineError.clipNotFound
    }

    mutating func updateTrackClip(id: UUID, segments: [SourceSegment]) throws {
        if cutaways.contains(where: { $0.id == id }) {
            try updateCutaway(id: id, segments: segments)
            return
        }
        if primaryTimeline.contains(where: { $0.id == id }) {
            try updateTimelineClip(id: id, segments: segments)
            return
        }
        let selected = segments.filter { $0.duration.isPositive }
        guard !selected.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
        guard let trackIndex = tracks.firstIndex(where: { track in track.clips.contains { $0.id == id } }),
              let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let oldEnd = tracks[trackIndex].clips[clipIndex].timelineEnd
        let difference = selected.reduce(.zero) { $0 + $1.duration } - tracks[trackIndex].clips[clipIndex].duration
        var updated = tracks[trackIndex].clips[clipIndex]
        updated.segments = selected
        if !tracks[trackIndex].isMagnetic { try validateAbsolutePlacement(updated, on: tracks[trackIndex]) }
        tracks[trackIndex].clips[clipIndex] = updated
        for index in tracks[trackIndex].clips.indices where index != clipIndex && tracks[trackIndex].isMagnetic && tracks[trackIndex].clips[index].timelineStart >= oldEnd {
            tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart + difference
        }
    }

    mutating func trimTrackClipEnd(id: UUID, at playhead: ProjectTime) throws {
        ensureTrackModel()
        guard let trackIndex = tracks.firstIndex(where: { track in track.clips.contains { $0.id == id } }),
              let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let clip = tracks[trackIndex].clips[clipIndex]
        guard playhead > clip.timelineStart, playhead < clip.timelineEnd else {
            throw ProjectTimelineError.cannotTrimAtPlayhead
        }

        let retainedDuration = playhead - clip.timelineStart
        var remaining = retainedDuration
        var retainedSegments: [SourceSegment] = []
        for segment in clip.segments where remaining.isPositive {
            let duration = min(segment.duration, remaining)
            retainedSegments.append(SourceSegment(sourceRange: ProjectTimeRange(
                start: segment.sourceRange.start,
                duration: duration
            )))
            remaining = remaining - duration
        }
        guard !retainedSegments.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }

        if cutaways.contains(where: { $0.id == id }) {
            try updateCutaway(id: id, segments: retainedSegments)
            return
        }
        let oldEnd = clip.timelineEnd
        let removedDuration = clip.duration - retainedDuration
        tracks[trackIndex].clips[clipIndex].segments = retainedSegments
        for index in tracks[trackIndex].clips.indices where tracks[trackIndex].isMagnetic && tracks[trackIndex].clips[index].timelineStart >= oldEnd {
            tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart - removedDuration
        }
        removeInvalidBetweenTransitions(on: [tracks[trackIndex].id])
    }

    mutating func positionAdditionalTrackClip(
        id: UUID,
        edge: TimelineClipPositionEdge,
        at playhead: ProjectTime
    ) throws {
        ensureTrackModel()
        guard playhead >= .zero else { throw ProjectTimelineError.invalidPlayhead }
        guard let trackIndex = tracks.firstIndex(where: { track in track.clips.contains { $0.id == id } }),
              let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        guard tracks[trackIndex].role == .additional, !tracks[trackIndex].isMagnetic,
              !cutaways.contains(where: { $0.id == id }) else {
            throw ProjectTimelineError.absolutePositioningRequiresAdditionalTrack
        }

        let clip = tracks[trackIndex].clips[clipIndex]
        let positionedStart = edge == .head ? playhead : playhead - clip.duration
        guard positionedStart != clip.timelineStart else { return }
        guard !transitions.contains(where: {
            $0.trackID == tracks[trackIndex].id &&
                ($0.leadingClipID == id || $0.trailingClipID == id)
        }) else {
            throw ProjectTimelineError.clipPositionHasTransition
        }

        var positionedClip = clip
        positionedClip.timelineStart = positionedStart
        if positionedClip.visibleDuration.isPositive {
            let overlapsAnotherClip = tracks[trackIndex].clips.contains { other in
                guard other.id != id, other.visibleDuration.isPositive else { return false }
                return positionedClip.visibleTimelineStart < other.visibleTimelineEnd &&
                    other.visibleTimelineStart < positionedClip.visibleTimelineEnd
            }
            guard !overlapsAnotherClip else {
                throw ProjectTimelineError.clipPositionOverlap(tracks[trackIndex].name)
            }
        }

        tracks[trackIndex].clips[clipIndex].timelineStart = positionedStart
    }

    // Unlike an ordered move, a nudge changes only this clip's absolute time
    // (and linked sound for picture). Validate every affected track before commit.
    mutating func nudgeAdditionalTrackClip(id: UUID, byFrames frames: Int) throws {
        try nudgeTrackClips(ids: [id], byFrames: frames)
    }

    mutating func nudgeTrackClips(ids: Set<UUID>, byFrames frames: Int) throws {
        guard frames != 0 else { return }
        guard !ids.isEmpty, let sourceTrack = tracks.first(where: { ids.isSubset(of: $0.clips.map(\.id)) }) else {
            throw ProjectTimelineError.clipNotFound
        }
        guard sourceTrack.role == .additional, !sourceTrack.isMagnetic else {
            throw ProjectTimelineError.absolutePositioningRequiresAdditionalTrack
        }
        let rate = format.frameRate ?? 30
        let frameRate = rate.isFinite && rate > 0 ? rate : 30
        let delta = ProjectTime(seconds: Double(frames) / frameRate)
        let members = sourceTrack.clips.filter { ids.contains($0.id) }
        var movingIDs = ids
        if sourceTrack.kind == .video {
            movingIDs.formUnion(members.compactMap(\.linkedClipID))
        }
        var candidate = self
        for trackIndex in tracks.indices {
            for clipIndex in tracks[trackIndex].clips.indices {
                let clip = tracks[trackIndex].clips[clipIndex]
                guard movingIDs.contains(clip.id) else { continue }
                var positioned = clip
                positioned.timelineStart = clip.timelineStart + delta
                // Preserve existing pre-roll from tail alignment, but do not
                // let a nudge create pre-roll or hide the entire clip.
                guard (clip.timelineStart < .zero || positioned.timelineStart >= .zero),
                      positioned.timelineEnd > .zero else {
                    throw ProjectTimelineError.clipNudgeBeforeTimeline
                }
                guard !transitions.contains(where: {
                    $0.leadingClipID == clip.id || $0.trailingClipID == clip.id
                }) else { throw ProjectTimelineError.clipPositionHasTransition }
                // Check the swept interval as well as the final position so a
                // short neighbor cannot be jumped over in a single frame.
                let occupiedStart = min(clip.visibleTimelineStart, positioned.visibleTimelineStart)
                let occupiedEnd = max(clip.visibleTimelineEnd, positioned.visibleTimelineEnd)
                guard !tracks[trackIndex].clips.contains(where: { other in
                    !movingIDs.contains(other.id) && other.visibleDuration.isPositive &&
                        occupiedStart < other.visibleTimelineEnd && other.visibleTimelineStart < occupiedEnd
                }) else { throw ProjectTimelineError.clipPositionOverlap(tracks[trackIndex].name) }
                candidate.tracks[trackIndex].clips[clipIndex] = positioned
            }
        }
        for source in members where sourceTrack.kind == .audio && source.linkedClipID != nil {
            let id = source.id
            candidate.disconnectLinkedClip(id)
            if let trackIndex = candidate.tracks.firstIndex(where: { $0.id == sourceTrack.id }),
               let clipIndex = candidate.tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) {
                candidate.tracks[trackIndex].clips[clipIndex].isIndependentAudio = true
            }
        }
        for index in candidate.cutaways.indices where movingIDs.contains(candidate.cutaways[index].id) {
            if let clip = candidate.timelineClip(id: candidate.cutaways[index].id) {
                guard clip.timelineStart >= .zero, clip.timelineEnd <= duration else {
                    throw ProjectTimelineError.cutawayDoesNotFit
                }
                candidate.cutaways[index].start = clip.timelineStart
            }
        }
        candidate.synchronizeTracksToLegacyTimeline()
        self = candidate
    }

    mutating func renameTrackClip(id: UUID, to requestedName: String) throws {
        if primaryTimeline.contains(where: { $0.id == id }) {
            try renameTimelineClip(id: id, to: requestedName)
            return
        }
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ProjectTimelineError.invalidName }
        guard let trackIndex = tracks.firstIndex(where: { track in track.clips.contains { $0.id == id } }),
              let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        guard !tracks.flatMap(\.clips).contains(where: {
            $0.id != id && $0.displayName.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { throw ProjectTimelineError.duplicateName }
        tracks[trackIndex].clips[clipIndex].customName = name
        if let linkedID = tracks[trackIndex].clips[clipIndex].linkedClipID,
           let linkedTrack = tracks.firstIndex(where: { track in track.clips.contains { $0.id == linkedID } }),
           let linkedClip = tracks[linkedTrack].clips.firstIndex(where: { $0.id == linkedID }) {
            tracks[linkedTrack].clips[linkedClip].customName = tracks[linkedTrack].kind == .audio ? "\(name) Audio" : name
        }
    }

    mutating func removeTrackClip(id: UUID) throws {
		if try removeFreezeFrameWithSilence(id: id) { return }
        if cutaways.contains(where: { $0.id == id }) {
            var candidate = self
            let oldTracks = tracks
            let linkedID = timelineClip(id: id)?.linkedClipID
            candidate.cutaways.removeAll { $0.id == id }
            try candidate.removeTrackClip(id: id)
            if let linkedID, candidate.timelineClip(id: linkedID) != nil {
                try candidate.removeTrackClip(id: linkedID)
            }
            try candidate.finishTrackPositionChanges(from: oldTracks, movingVideo: true)
            self = candidate
            return
        }
        if primaryTimeline.contains(where: { $0.id == id }) {
            try removeClip(id: id)
            return
        }
        guard let trackIndex = tracks.firstIndex(where: { track in track.clips.contains { $0.id == id } }),
              let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let removed = tracks[trackIndex].clips.remove(at: clipIndex)
        for index in tracks[trackIndex].clips.indices where tracks[trackIndex].isMagnetic && tracks[trackIndex].clips[index].timelineStart >= removed.timelineEnd {
            tracks[trackIndex].clips[index].timelineStart = tracks[trackIndex].clips[index].timelineStart - removed.duration
        }
        transitions.removeAll { $0.leadingClipID == id || $0.trailingClipID == id }
    }

	func freezeFrameClipIDs(linkedToSilenceSource assetID: UUID) -> [UUID] {
		guard asset(id: assetID)?.generator?.kind == .silence else { return [] }
		return tracks.filter { $0.kind == .audio }.flatMap(\.sortedClips).compactMap { silence in
			guard silence.assetID == assetID, let holdID = silence.linkedClipID,
			      let pair = freezeFramePair(id: holdID), pair.silence.id == silence.id else { return nil }
			return holdID
		}
	}

	private func freezeFramePair(id: UUID) -> (videoIndex: Int, hold: TimelineClip, audioIndex: Int, silence: TimelineClip)? {
		guard let videoIndex = tracks.firstIndex(where: { $0.kind == .video && $0.clips.contains { $0.id == id } }),
		      let hold = tracks[videoIndex].clips.first(where: { $0.id == id }),
		      asset(id: hold.assetID)?.image != nil,
		      let silenceID = hold.linkedClipID,
		      let audioIndex = tracks.firstIndex(where: { $0.kind == .audio && $0.clips.contains { $0.id == silenceID } }),
		      let silence = tracks[audioIndex].clips.first(where: { $0.id == silenceID }),
		      silence.linkedClipID == id, asset(id: silence.assetID)?.generator?.kind == .silence else { return nil }

		return (videoIndex, hold, audioIndex, silence)
	}

	private mutating func removeFreezeFrameWithSilence(id: UUID) throws -> Bool {
		guard let (videoIndex, hold, audioIndex, silence) = freezeFramePair(id: id) else { return false }
		let silenceID = silence.id

		var candidate = self
		let ripple = tracks[videoIndex].isMagnetic
		for (index, removed) in [(videoIndex, hold), (audioIndex, silence)] {
			candidate.tracks[index].clips.removeAll { $0.id == removed.id }
			if ripple {
				for clipIndex in candidate.tracks[index].clips.indices
					where candidate.tracks[index].clips[clipIndex].timelineStart >= removed.timelineEnd {
					candidate.tracks[index].clips[clipIndex].timelineStart =
						candidate.tracks[index].clips[clipIndex].timelineStart - removed.duration
				}
			}
		}
		candidate.cutaways.removeAll { $0.id == id }
		candidate.transitions.removeAll {
			$0.leadingClipID == id || $0.trailingClipID == id ||
				$0.leadingClipID == silenceID || $0.trailingClipID == silenceID
		}
		try candidate.finishTrackPositionChanges(from: tracks, movingVideo: true)
		if candidate.sourceAssetTimelineUseCount(silence.assetID) == 0 {
			for index in candidate.folders.indices {
				candidate.folders[index].assetIDs.removeAll { $0 == silence.assetID }
			}
			candidate.media.removeAll { $0.id == silence.assetID }
		}
		self = candidate
		return true
	}

	nonisolated mutating func removeOrphanedFreezeFrameSilence() {
		let silenceAssets = Set(media.filter { $0.generator?.kind == .silence }.map(\.id))
		guard !silenceAssets.isEmpty else { return }
		let existingIDs = Set(tracks.flatMap(\.clips).map(\.id))
		var removedIDs = Set<UUID>()
		for index in tracks.indices where tracks[index].kind == .audio {
			tracks[index].clips.removeAll { clip in
				guard silenceAssets.contains(clip.assetID), let partner = clip.linkedClipID,
				      !existingIDs.contains(partner) else { return false }
				removedIDs.insert(clip.id)
				return true
			}
		}
		primaryTimeline.removeAll { removedIDs.contains($0.id) }
		transitions.removeAll {
			$0.leadingClipID.map(removedIDs.contains) == true || $0.trailingClipID.map(removedIDs.contains) == true
		}
	}

    mutating func moveTrackClip(id: UUID, to destination: Int) throws {
        guard let track = tracks.first(where: { $0.clips.contains { $0.id == id } }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let others = track.sortedClips.filter { $0.id != id }
        if destination <= 0 {
            try moveTrackClip(id: id, to: .start, targetID: id)
        } else if destination >= others.count {
            try moveTrackClip(id: id, to: .end, targetID: id)
        } else {
            try moveTrackClip(id: id, to: .before, targetID: others[destination].id)
        }
    }

    @discardableResult
    mutating func duplicateTrackClip(id sourceID: UUID, after targetID: UUID) throws -> UUID {
        ensureTrackModel()
        guard let sourceTrackIndex = tracks.firstIndex(where: { $0.clips.contains { $0.id == sourceID } }),
              let source = tracks[sourceTrackIndex].clips.first(where: { $0.id == sourceID }),
              let targetTrackIndex = tracks.firstIndex(where: { $0.clips.contains { $0.id == targetID } }) else {
            throw ProjectTimelineError.clipNotFound
        }
        guard tracks[sourceTrackIndex].kind == tracks[targetTrackIndex].kind else {
            throw ProjectTimelineError.incompatibleTrackKind
        }

        var copied = source
        copied.id = UUID()
		copied.captionParentID = source.id
        copied.effectDefaultsTrackID = nil
        copied.linkedClipID = nil
        copied.isIndependentAudio = tracks[targetTrackIndex].role == .primaryAudio
        copied.timelineStart = .zero
        copied.customName = uniqueCopiedClipName(for: source)

        var destinationClips = tracks[targetTrackIndex].sortedClips
        guard let targetIndex = destinationClips.firstIndex(where: { $0.id == targetID }) else {
            throw ProjectTimelineError.clipNotFound
        }
        destinationClips.insert(copied, at: targetIndex + 1)
        if tracks[targetTrackIndex].isMagnetic {
            tracks[targetTrackIndex].clips = arranged(destinationClips, preservingGapsOf: tracks[targetTrackIndex].sortedClips)
        } else {
            copied.timelineStart = destinationClips[targetIndex].timelineEnd
            try validateAbsolutePlacement(copied, on: tracks[targetTrackIndex])
            tracks[targetTrackIndex].clips.append(copied)
        }
        if tracks[targetTrackIndex].role == .primaryVideo,
           let linkedID = source.linkedClipID,
           let sourceAudio = timelineClip(id: linkedID),
           let audioIndex = tracks.firstIndex(where: { $0.role == .primaryAudio }) {
            var audio = sourceAudio
            audio.id = UUID()
			audio.captionParentID = sourceAudio.id
            audio.effectDefaultsTrackID = nil
            audio.linkedClipID = copied.id
            audio.timelineStart = timelineClip(id: copied.id)?.timelineStart ?? .zero
            if let index = tracks[targetTrackIndex].clips.firstIndex(where: { $0.id == copied.id }) {
                tracks[targetTrackIndex].clips[index].linkedClipID = audio.id
            }
            tracks[audioIndex].clips.append(audio)
            for video in tracks[targetTrackIndex].clips {
                if let index = tracks[audioIndex].clips.firstIndex(where: { $0.id == video.linkedClipID }) {
                    tracks[audioIndex].clips[index].timelineStart = video.timelineStart
                }
            }
        }
        for transition in transitions {
            guard let track = track(id: transition.trackID) else { continue }
            try validateTransition(transition, on: track)
        }
        synchronizeTracksToLegacyTimeline()
        return copied.id
    }

    mutating func moveTrackClip(id sourceID: UUID, after targetID: UUID) throws {
        try moveTrackClip(id: sourceID, to: .after, targetID: targetID)
    }

    // Commit only after transition and linked-track validation succeeds.
    mutating func moveTrackClip(id sourceID: UUID, to destination: TimelineMoveDestination, targetID: UUID, destinationTrackID: UUID? = nil, playhead: ProjectTime? = nil) throws {
        try moveTrackClips(ids: [sourceID], to: destination, targetID: targetID, destinationTrackID: destinationTrackID, playhead: playhead)
    }

    mutating func moveTrackClips(ids: Set<UUID>, to destination: TimelineMoveDestination, targetID: UUID,
                                 destinationTrackID: UUID? = nil, playhead: ProjectTime? = nil) throws {
        var candidate = self
        try candidate.performTrackMove(ids: ids, to: destination, targetID: targetID, destinationTrackID: destinationTrackID, playhead: playhead)
        self = candidate
    }

    private mutating func performTrackMove(ids: Set<UUID>, to destination: TimelineMoveDestination, targetID: UUID, destinationTrackID: UUID?, playhead: ProjectTime?) throws {
        ensureTrackModel()
        guard !ids.isEmpty, let sourceIndex = tracks.firstIndex(where: { ids.isSubset(of: $0.clips.map(\.id)) }),
              let targetIndex = tracks.firstIndex(where: { track in
                  if let destinationTrackID, destination == .start || destination == .end || destination == .playhead { return track.id == destinationTrackID }
                  return track.clips.contains { $0.id == targetID }
              }) else { throw ProjectTimelineError.clipNotFound }
        guard tracks[sourceIndex].kind == tracks[targetIndex].kind else { throw ProjectTimelineError.incompatibleTrackKind }
        if ids.contains(targetID) && (destination == .before || destination == .after) { return }
        let oldTracks = tracks
        let sourceOrder = tracks[sourceIndex].sortedClips
        let members = sourceOrder.filter { ids.contains($0.id) }
        guard let first = members.first, let last = members.last else { throw ProjectTimelineError.clipNotFound }
        var remaining = sourceOrder.filter { !ids.contains($0.id) }
        if sourceIndex != targetIndex && tracks[sourceIndex].isMagnetic {
            for index in remaining.indices {
                let start = remaining[index].timelineStart
                let removed = members.filter { $0.timelineEnd <= start }.reduce(ProjectTime.zero) { $0 + $1.duration }
                remaining[index].timelineStart = start - removed
            }
        }
        if !tracks[targetIndex].isMagnetic {
            let neighbors = tracks[targetIndex].clips.filter { !ids.contains($0.id) }
            let start: ProjectTime
            switch destination {
            case .start: start = .zero
            case .end: start = neighbors.map(\.timelineEnd).max() ?? .zero
            case .playhead:
                guard let playhead else { throw ProjectTimelineError.invalidPlayhead }
                start = playhead
            case .before, .after:
                guard let target = neighbors.first(where: { $0.id == targetID }) else { throw ProjectTimelineError.clipNotFound }
                start = destination == .before ? target.timelineStart - (last.timelineEnd - first.timelineStart) : target.timelineEnd
            }
            let delta = start - first.timelineStart
            tracks[sourceIndex].clips = remaining
            for var clip in members {
                clip.timelineStart = clip.timelineStart + delta
                try validateAbsolutePlacement(clip, on: tracks[targetIndex])
                tracks[targetIndex].clips.append(clip)
            }
            try finishTrackPositionChanges(from: oldTracks, movingVideo: tracks[sourceIndex].kind == .video)
            return
        }
        guard destination != .playhead else { throw ProjectTimelineError.absolutePositioningRequiresAdditionalTrack }
        var destinationOrder = sourceIndex == targetIndex ? remaining : tracks[targetIndex].sortedClips
        let insertion: Int
        switch destination {
        case .playhead: throw ProjectTimelineError.absolutePositioningRequiresAdditionalTrack
        case .start: insertion = 0
        case .end: insertion = destinationOrder.count
        case .before, .after:
            guard let index = destinationOrder.firstIndex(where: { $0.id == targetID }) else { throw ProjectTimelineError.clipNotFound }
            insertion = index + (destination == .after ? 1 : 0)
        }
        destinationOrder.insert(contentsOf: members, at: insertion)
        if sourceIndex == targetIndex && destinationOrder == sourceOrder && members.count == 1 { return }
        if sourceIndex != targetIndex { tracks[sourceIndex].clips = remaining }
        var joined = Set(members.dropFirst().map(\.id))
        if members.count > 1 && destination == .after { joined.insert(first.id) }
        if members.count > 1 && destination == .before { joined.insert(targetID) }
        tracks[targetIndex].clips = arranged(destinationOrder, preservingGapsOf: oldTracks[targetIndex].sortedClips, joined: joined)

        try finishTrackPositionChanges(from: oldTracks, movingVideo: tracks[sourceIndex].kind == .video)
    }

    private mutating func finishTrackPositionChanges(from oldTracks: [TimelineTrack], movingVideo: Bool) throws {
        // Picture movement carries linked audio, including picture moved between
        // compatible tracks. Moving audio directly makes that audio independent.
        if movingVideo {
            let videoClips = tracks.filter { $0.kind == .video }.flatMap(\.clips)
            for video in videoClips {
                guard let audioID = video.linkedClipID else { continue }
                for audioTrack in tracks.indices {
                    if let audioIndex = tracks[audioTrack].clips.firstIndex(where: { $0.id == audioID }) {
                        tracks[audioTrack].clips[audioIndex].timelineStart = video.timelineStart
                    }
                }
            }
        } else {
            // Ripple movement can reposition neighboring audio as well. Detach
            // every changed audio instance so later picture edits cannot reset it.
            let changedAudio = tracks.flatMap { track -> [UUID] in
                guard track.kind == .audio else { return [] }
                return track.clips.compactMap { audio in
                    guard let oldTrack = oldTracks.first(where: { $0.clips.contains { $0.id == audio.id } }),
                          let oldClip = oldTrack.clips.first(where: { $0.id == audio.id }),
                          oldTrack.id != track.id || oldClip.timelineStart != audio.timelineStart else { return nil }
                    return audio.id
                }
            }
            for id in changedAudio {
                disconnectLinkedClip(id)
                if !primaryTimeline.contains(where: { $0.id == id }),
                   let track = tracks.firstIndex(where: { $0.clips.contains { $0.id == id } }),
                   let index = tracks[track].clips.firstIndex(where: { $0.id == id }) {
                    tracks[track].clips[index].isIndependentAudio = true
                }
            }
        }
        let affectedTrackIDs = Set(tracks.filter { track in
            oldTracks.first(where: { $0.id == track.id })?.clips != track.clips
        }.map(\.id))
        for track in tracks where affectedTrackIDs.contains(track.id) {
            let ordered = track.sortedClips
            for (left, right) in zip(ordered, ordered.dropFirst()) where left.timelineEnd > right.timelineStart {
                throw ProjectTimelineError.transitionNotAvailable("This move would overlap clips on \(track.name). Move the linked audio or video clear first.")
            }
        }
        for transition in transitions where affectedTrackIDs.contains(transition.trackID) {
            guard let track = track(id: transition.trackID),
                  [transition.leadingClipID, transition.trailingClipID].compactMap({ $0 }).allSatisfy({ id in track.clips.contains { $0.id == id } }) else {
                throw ProjectTimelineError.transitionNotAvailable("This move would separate a clip from its transition. Remove the transition before moving the clip.")
            }
            try validateTransition(transition, on: track)
        }
        for index in cutaways.indices {
            if let moved = timelineClip(id: cutaways[index].id) { cutaways[index].start = moved.timelineStart }
        }
        synchronizeTracksToLegacyTimeline()
    }

    private func arranged(_ clips: [TimelineClip], preservingGapsOf original: [TimelineClip], joined: Set<UUID> = []) -> [TimelineClip] {
        var result = clips
        let gaps = zip(original, original.dropFirst()).map { max($1.timelineStart - $0.timelineEnd, .zero) }
        var cursor = original.first?.timelineStart ?? .zero
        for index in result.indices {
            result[index].timelineStart = cursor
            cursor = cursor + result[index].duration
            if index < gaps.count && index + 1 < result.count && !joined.contains(result[index + 1].id) { cursor = cursor + gaps[index] }
        }
        return result
    }

    nonisolated mutating func synchronizeTracksToLegacyTimeline() {
        primaryTimeline = tracks.flatMap { track -> [TimelineClip] in
            if track.role == .primaryVideo { return track.sortedClips }
            if track.role == .primaryAudio {
                return track.sortedClips.filter { !$0.isIndependentAudio && asset(id: $0.assetID)?.hasVideo == false }
            }
            return []
        }.sorted { $0.timelineStart < $1.timelineStart }
    }

    private mutating func disconnectLinkedClip(_ id: UUID) {
        guard let linkedID = timelineClip(id: id)?.linkedClipID else { return }
        for trackIndex in tracks.indices {
            for clipIndex in tracks[trackIndex].clips.indices {
                if tracks[trackIndex].clips[clipIndex].id == id ||
                    tracks[trackIndex].clips[clipIndex].id == linkedID {
                    tracks[trackIndex].clips[clipIndex].linkedClipID = nil
                }
            }
        }
    }

    private mutating func removeInvalidBetweenTransitions(on trackIDs: Set<UUID>) {
        let affectedTracks = Dictionary(uniqueKeysWithValues: tracks
            .filter { trackIDs.contains($0.id) }
            .map { ($0.id, $0) })
        transitions.removeAll { transition in
            guard trackIDs.contains(transition.trackID), transition.edge == .between,
                  let track = affectedTracks[transition.trackID] else { return false }
            let ordered = track.sortedClips
            guard let leading = transition.leadingClipID,
                  let trailing = transition.trailingClipID,
                  let leadingIndex = ordered.firstIndex(where: { $0.id == leading }),
                  let trailingIndex = ordered.firstIndex(where: { $0.id == trailing }) else { return true }
            return trailingIndex != leadingIndex + 1
        }
    }

    private func uniqueCopiedClipName(for clip: TimelineClip) -> String {
        let base = "\(clip.displayName) Copy"
        let used = Set(tracks.flatMap(\.clips).map { $0.displayName.lowercased() })
        guard used.contains(base.lowercased()) else { return base }
        var ordinal = 2
        while used.contains("\(base) \(ordinal)".lowercased()) { ordinal += 1 }
        return "\(base) \(ordinal)"
    }

    mutating func addTransition(_ transition: TimelineTransition) throws {
        ensureTrackModel()
        guard let track = track(id: transition.trackID) else { throw ProjectTimelineError.trackNotFound }
        guard transition.duration.isPositive else {
            throw ProjectTimelineError.transitionNotAvailable("Enter a transition duration greater than zero.")
        }
        guard !transitions.contains(where: {
            $0.trackID == transition.trackID &&
                $0.leadingClipID == transition.leadingClipID &&
                $0.trailingClipID == transition.trailingClipID
        }) else {
            throw ProjectTimelineError.transitionNotAvailable("A transition already exists at this edit.")
        }
        try validateTransition(transition, on: track)
        transitions.append(transition)
    }

    @discardableResult
    mutating func addTransitionBatch(_ additions: [TimelineTransition]) throws -> [TimelineTransition] {
        var candidate = self
        let prepared = try candidate.addTransitionBatchUnchecked(additions)
        self = candidate
        return prepared
    }

    private mutating func addTransitionBatchUnchecked(
        _ additions: [TimelineTransition]
    ) throws -> [TimelineTransition] {
        ensureTrackModel()
        var prepared = additions
        assignBundleIDs(to: &prepared)

        for index in prepared.indices {
            var transition = prepared[index]
            if let existingIndex = transitions.firstIndex(where: {
                $0.trackID == transition.trackID &&
                    $0.leadingClipID == transition.leadingClipID &&
                    $0.trailingClipID == transition.trailingClipID
            }) {
                let existing = transitions[existingIndex]
                guard canAdoptLegacyTransition(existing, as: transition, within: prepared) else {
                    throw ProjectTimelineError.transitionNotAvailable("A transition already exists at this edit.")
                }
                guard let track = track(id: transition.trackID) else {
                    throw ProjectTimelineError.trackNotFound
                }
                try validateTransition(transition, on: track)
                transition.id = existing.id
                transitions[existingIndex] = transition
                prepared[index] = transition
            } else {
                try addTransition(transition)
            }
        }
        return prepared
    }

    func linkedTransition(to transition: TimelineTransition) -> TimelineTransition? {
        transitions.first { other in
            guard other.id != transition.id else { return false }
            if let bundle = transition.bundleID { return other.bundleID == bundle }
            return other.bundleID == nil && transitionsCanShareBundle(transition, other)
        }
    }

    mutating func updateTransition(_ transition: TimelineTransition,
                                   linkedAudio: TimelineTransition? = nil,
                                   managesLinkedAudio: Bool = false) throws {
        guard let original = transitions.first(where: { $0.id == transition.id }) else {
            throw ProjectTimelineError.transitionNotAvailable("The selected transition is no longer available.")
        }
        let companion = linkedTransition(to: original)
        var candidate = self
        var replacements = [transition]
        if managesLinkedAudio, case .video = transition.kind, transition.edge == .between {
            if var audio = linkedAudio {
                if let companion { audio.id = companion.id; audio.customName = companion.customName }
                audio.duration = transition.duration
                replacements.append(audio)
            } else {
                replacements[0].bundleID = nil
            }
        } else if var companion, transition.edge == .between {
            companion.duration = transition.duration
            replacements.append(companion)
        }
        let replacedIDs = Set(replacements.map(\.id)).union(
            managesLinkedAudio ? Set(companion.map { [$0.id] } ?? []) : [])
        candidate.transitions.removeAll { replacedIDs.contains($0.id) }
        _ = try candidate.addTransitionBatch(replacements)
        self = candidate
    }

    mutating func removeTransition(id: UUID) {
        guard let transition = transitions.first(where: { $0.id == id }) else { return }
        if let bundleID = transition.bundleID {
            transitions.removeAll { $0.bundleID == bundleID }
            return
        }
        let legacyCounterpartIDs = Set(transitions.compactMap { candidate -> UUID? in
            guard candidate.id != transition.id,
                  candidate.bundleID == nil,
                  transition.normalizedCustomName == nil,
                  candidate.normalizedCustomName == nil,
                  transitionsCanShareBundle(transition, candidate) else { return nil }
            return candidate.id
        })
        transitions.removeAll { $0.id == id || legacyCounterpartIDs.contains($0.id) }
    }

    private mutating func assignBundleIDs(to transitions: inout [TimelineTransition]) {
        for videoIndex in transitions.indices {
            guard case .video = transitions[videoIndex].kind else { continue }
            for audioIndex in transitions.indices where audioIndex != videoIndex {
                guard transitionsCanShareBundle(transitions[videoIndex], transitions[audioIndex]) else { continue }
                let bundleID = transitions[videoIndex].bundleID ?? transitions[audioIndex].bundleID ?? UUID()
                transitions[videoIndex].bundleID = bundleID
                transitions[audioIndex].bundleID = bundleID
                break
            }
        }
    }

    private func canAdoptLegacyTransition(
        _ existing: TimelineTransition,
        as replacement: TimelineTransition,
        within additions: [TimelineTransition]
    ) -> Bool {
        guard existing.bundleID == nil,
              existing.normalizedCustomName == nil,
              existing.kind == replacement.kind,
              existing.duration == replacement.duration,
              let bundleID = replacement.bundleID else { return false }
        return additions.contains { candidate in
            candidate.id != replacement.id && candidate.bundleID == bundleID
        }
    }

    private func transitionsCanShareBundle(
        _ first: TimelineTransition,
        _ second: TimelineTransition
    ) -> Bool {
        let video: TimelineTransition
        let audio: TimelineTransition
        switch (first.kind, second.kind) {
        case (.video, .audio):
            video = first
            audio = second
        case (.audio, .video):
            video = second
            audio = first
        default:
            return false
        }
        guard video.edge == audio.edge,
              video.duration == audio.duration,
              transitionKindsAreLinked(video.kind, audio.kind),
              linkedClipIDs(video.leadingClipID, audio.leadingClipID),
              linkedClipIDs(video.trailingClipID, audio.trailingClipID) else { return false }
        return true
    }

    private func transitionKindsAreLinked(
        _ videoKind: TimelineTransitionKind,
        _ audioKind: TimelineTransitionKind
    ) -> Bool {
        guard case .video(let videoType) = videoKind,
              case .audio(let audioType) = audioKind else { return false }
        if videoType == .fade { return audioType == .fade }
        return audioType == .crossFade || audioType == .fadeOutIn
    }

    private func linkedClipIDs(_ videoClipID: UUID?, _ audioClipID: UUID?) -> Bool {
        switch (videoClipID, audioClipID) {
        case (nil, nil):
            return true
        case (.some(let videoClipID), .some(let audioClipID)):
            return timelineClip(id: videoClipID)?.linkedClipID == audioClipID &&
                timelineClip(id: audioClipID)?.linkedClipID == videoClipID
        default:
            return false
        }
    }

    func validateTransition(_ transition: TimelineTransition, on track: TimelineTrack) throws {
        guard transition.duration.isPositive else {
            throw ProjectTimelineError.transitionNotAvailable("Enter a transition duration greater than zero.")
        }
        let leading = transition.leadingClipID.flatMap { id in track.clips.first { $0.id == id } }
        let trailing = transition.trailingClipID.flatMap { id in track.clips.first { $0.id == id } }
        if transition.edge == .between {
            guard let leading, let trailing, leading.timelineEnd == trailing.timelineStart else {
                throw ProjectTimelineError.transitionNotAvailable("Cross transitions require two clips that meet at the same edit.")
            }
            let half = ProjectTime(seconds: transition.duration.seconds / 2)
            let shortClips = [leading, trailing].filter { $0.duration < half }
            if !shortClips.isEmpty {
                throw ProjectTimelineError.transitionNotAvailable(
                    shortClips.map(transitionTooShortMessage).joined(separator: " "))
            }
            let fadesThroughBlackOrSilence = transition.kind == .video(.fadeOutIn)
                || transition.kind == .video(.fadeThroughWhite)
                || transition.kind == .audio(.fadeOutIn)
            if !fadesThroughBlackOrSilence {
                var shortages: [String] = []
                let after = sourceHandleAfter(leading)
                let before = sourceHandleBefore(trailing)
                if asset(id: leading.assetID)?.generator == nil && after < half {
                    shortages.append(transitionTooShortMessage(leading))
                }
                if asset(id: trailing.assetID)?.generator == nil && before < half {
                    shortages.append(transitionTooShortMessage(trailing))
                }
                if !shortages.isEmpty {
                    throw ProjectTimelineError.transitionNotAvailable(shortages.joined(separator: " "))
                }
            }
        } else {
            guard let clip = leading ?? trailing, transition.duration < clip.duration else {
                throw ProjectTimelineError.transitionNotAvailable("The transition must be shorter than the clip.")
            }
        }
    }

    private func transitionTooShortMessage(_ clip: TimelineClip) -> String {
        "\(clip.displayName) is too short for this transition. Give the clip more time in the Cutting Board and try again."
    }

    private func sourceHandleBefore(_ clip: TimelineClip) -> ProjectTime {
        clip.segments.first?.sourceRange.start ?? .zero
    }

    private func sourceHandleAfter(_ clip: TimelineClip) -> ProjectTime {
        guard let asset = asset(id: clip.assetID), let last = clip.segments.last else { return .zero }
        return max(asset.duration - last.sourceRange.end, .zero)
    }

    private mutating func shiftTransitions(onTrack trackID: UUID, atOrAfter time: ProjectTime, by amount: ProjectTime) {}
    nonisolated mutating func applyProjectFormat(_ requestedFormat: ProjectFormat) {
        guard requestedFormat.mode == .automatic else {
            format = requestedFormat
            return
        }
        format = ProjectFormat(mode: .automatic)
        guard let asset = primaryTimeline.compactMap({ clip in
            self.asset(id: clip.assetID)
        }).first(where: \.hasVideo),
              let width = asset.naturalWidth,
              let height = asset.naturalHeight else { return }
        let scale = asset.image == nil ? 1.0 : min(1.0, 8192.0 / Double(max(width, height)))
        format.width = asset.image == nil ? width : max(2, Int(Double(width) * scale) / 2 * 2)
        format.height = asset.image == nil ? height : max(2, Int(Double(height) * scale) / 2 * 2)
        format.frameRate = ProjectFormat.stableFrameRate(asset.frameRate ?? 30)
    }

    mutating func append(asset: MediaAssetRecord, segments: [SourceSegment]? = nil) throws -> UUID {
        let clip = labelForInsertion(try makeTimelineClip(asset: asset, segments: segments))
        primaryTimeline.append(clip)
        resolveAutomaticFormat(from: asset)
        synchronizeLegacyTimelineToTracks()
        return clip.id
    }

    mutating func insert(asset: MediaAssetRecord, segments: [SourceSegment]? = nil, at playhead: ProjectTime) throws -> UUID {
        var incoming = try makeTimelineClip(asset: asset, segments: segments)
        let destination = try timelineDestination(at: playhead, allowsEnd: true)
        if let destination, destination.offset > .zero, destination.offset < destination.clip.duration {
            let halves = try labeledSplit(at: destination.index, offset: destination.offset)
            primaryTimeline.replaceSubrange(destination.index...destination.index, with: [halves.0, halves.1])
            incoming = labelForInsertion(incoming)
            primaryTimeline.insert(incoming, at: destination.index + 1)
        } else if let destination {
            incoming = labelForInsertion(incoming)
            let insertionIndex = destination.offset == destination.clip.duration
                ? destination.index + 1
                : destination.index
            primaryTimeline.insert(incoming, at: insertionIndex)
        } else {
            incoming = labelForInsertion(incoming)
            primaryTimeline.append(incoming)
        }
        resolveAutomaticFormat(from: asset)
        synchronizeLegacyTimelineToTracks()
        return incoming.id
    }

    mutating func replaceClipRemainder(
        with asset: MediaAssetRecord,
        segments: [SourceSegment]? = nil,
        at playhead: ProjectTime
    ) throws -> UUID {
        var incoming = try makeTimelineClip(asset: asset, segments: segments)
        guard let destination = try timelineDestination(at: playhead, allowsEnd: true) else {
            incoming = labelForInsertion(incoming)
            primaryTimeline.append(incoming)
            resolveAutomaticFormat(from: asset)
            synchronizeLegacyTimelineToTracks()
            return incoming.id
        }

        if destination.offset <= .zero {
            if incoming.assetID == destination.clip.assetID {
                ensureInstanceLabels(named: destination.clip.name)
                incoming.labelOrdinal = primaryTimeline[destination.index].labelOrdinal
            } else {
                primaryTimeline.remove(at: destination.index)
                incoming = labelForInsertion(incoming)
                primaryTimeline.insert(incoming, at: destination.index)
                resolveAutomaticFormat(from: asset)
                synchronizeLegacyTimelineToTracks()
                return incoming.id
            }
            primaryTimeline[destination.index] = incoming
        } else if destination.offset >= destination.clip.duration {
            incoming = labelForInsertion(incoming)
            primaryTimeline.insert(incoming, at: destination.index + 1)
        } else {
            ensureInstanceLabels(named: destination.clip.name)
            let labeledDestination = primaryTimeline[destination.index]
            var left = try split(labeledDestination, at: destination.offset).0
            left.labelOrdinal = labeledDestination.labelOrdinal
            primaryTimeline[destination.index] = left
            incoming = labelForInsertion(incoming)
            primaryTimeline.insert(incoming, at: destination.index + 1)
        }
        resolveAutomaticFormat(from: asset)
        synchronizeLegacyTimelineToTracks()
        return incoming.id
    }

    mutating func addCutaway(
        asset: MediaAssetRecord,
        segments: [SourceSegment]? = nil,
        at playhead: ProjectTime,
        audioMode: CutawayAudioMode
    ) throws -> UUID {
        guard asset.hasVideo else { throw ProjectTimelineError.audioOnlyCutaway }
        let selectedSegments = (segments ?? asset.sourceEdit).filter { $0.duration.isPositive }
        guard !selectedSegments.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
        var cutaway = TimelineCutaway(
            assetID: asset.id,
            name: asset.name,
            start: playhead,
            segments: selectedSegments,
            audioMode: audioMode
        )
        guard playhead >= .zero, cutaway.end <= duration else {
            throw ProjectTimelineError.cutawayDoesNotFit
        }
        guard !cutaways.contains(where: { existing in
            cutaway.start < existing.end && existing.start < cutaway.end
        }) else {
            throw ProjectTimelineError.cutawayOverlap
        }
        cutaway = labelForInsertion(cutaway)
        cutaways.append(cutaway)
        cutaways.sort { $0.start < $1.start }
        resolveAutomaticFormat(from: asset)
        synchronizeLegacyTimelineToTracks()
        return cutaway.id
    }

	@discardableResult
	mutating func insertFreezeFrame(_ image: MediaAssetRecord, at request: FreezeFrameRequest) throws -> UUID {
		guard let videoTrack = tracks.firstIndex(where: { $0.id == request.trackID && $0.kind == .video }),
		      let videoIndex = tracks[videoTrack].clips.firstIndex(where: { $0 == request.clip }),
		      request.clip.timelineStart <= request.time, request.time < request.clip.timelineEnd else {
			throw ProjectTimelineError.clipNotFound
		}
		guard image.image != nil, image.duration.isPositive else { throw ProjectTimelineError.emptyIncomingClip }

		var candidate = self
		var freeze = try makeTimelineClip(asset: image, segments: nil)
		let holdDuration = freeze.duration
		var insertions = [videoTrack: freeze]
		candidate.media.append(image)
		let original = request.clip
		if let linkedID = original.linkedClipID {
			guard let audioTrack = tracks.firstIndex(where: { $0.kind == .audio && $0.clips.contains { $0.id == linkedID } }),
			      let audio = tracks[audioTrack].clips.first(where: { $0.id == linkedID }),
			      audio.timelineStart == original.timelineStart, audio.segments == original.segments else {
				throw ProjectTimelineError.transitionNotAvailable("Align the linked audio with its video before adding a freeze frame.")
			}
			var generator = GeneratorDefinition()
			generator.kind = .silence
			generator.duration = holdDuration
			var silence = generator.assetRecord()
			silence.name = GeneratorSourceNaming.nextName(base: silence.name, usedNames: GeneratorSourceNaming.usedNames(in: candidate))
			candidate.media.append(silence)
			var clip = try makeTimelineClip(asset: silence, segments: nil)
			clip.isIndependentAudio = tracks[audioTrack].role == .primaryAudio
			clip.linkedClipID = freeze.id
			freeze.linkedClipID = clip.id
			insertions[audioTrack] = clip
			insertions[videoTrack] = freeze
		}

		var splitIDs: [UUID: (left: UUID, right: UUID)] = [:]
		if request.time > original.timelineStart {
			var (left, right) = try candidate.split(original, at: request.time - original.timelineStart)
			left.labelOrdinal = original.labelOrdinal
			right.name = original.customName ?? original.name
			right.customName = nil
			let names = Set(tracks.flatMap(\.clips).map { $0.displayName.lowercased() })
			right.labelOrdinal = nextAvailableLabelOrdinal(named: right.name, usedNames: names)
			splitIDs[original.id] = (left.id, right.id)
			if let oldAudio = original.linkedClipID, let leftAudio = left.linkedClipID, let rightAudio = right.linkedClipID {
				splitIDs[oldAudio] = (leftAudio, rightAudio)
			}
			candidate.tracks[videoTrack].clips.replaceSubrange(videoIndex...videoIndex, with: [left, right])
		}

		var shiftedIDs = Set<UUID>()
		for (trackIndex, var insertion) in insertions {
			insertion.timelineStart = request.time
			insertion.effectDefaultsTrackID = tracks[trackIndex].id
			for index in candidate.tracks[trackIndex].clips.indices
				where candidate.tracks[trackIndex].clips[index].timelineStart >= request.time {
				candidate.tracks[trackIndex].clips[index].timelineStart =
					candidate.tracks[trackIndex].clips[index].timelineStart + holdDuration
				shiftedIDs.insert(candidate.tracks[trackIndex].clips[index].id)
			}
			try candidate.validateAbsolutePlacement(insertion, on: candidate.tracks[trackIndex])
			candidate.tracks[trackIndex].clips.append(insertion)
			candidate.tracks[trackIndex].clips = candidate.tracks[trackIndex].sortedClips
		}

		for id in shiftedIDs {
			if let partner = candidate.timelineClip(id: id)?.linkedClipID, !shiftedIDs.contains(partner) {
				throw ProjectTimelineError.transitionNotAvailable("This freeze frame would move a clip away from linked media on another track. Unlink those clips before trying again.")
			}
		}
		let changedTracks = Set(insertions.keys.map { tracks[$0].id })
		for index in candidate.transitions.indices where changedTracks.contains(candidate.transitions[index].trackID) {
			var transition = candidate.transitions[index]
			if let id = transition.leadingClipID, let halves = splitIDs[id] { transition.leadingClipID = halves.right }
			if let id = transition.trailingClipID, let halves = splitIDs[id] { transition.trailingClipID = halves.left }
			if let track = candidate.track(id: transition.trackID) {
				try candidate.validateTransition(transition, on: track)
			}
			candidate.transitions[index] = transition
		}
		candidate.cutaways = cutaways.flatMap { cutaway -> [TimelineCutaway] in
			guard let halves = splitIDs[cutaway.id] else {
				var updated = cutaway
				if shiftedIDs.contains(cutaway.id) { updated.start = updated.start + holdDuration }
				return [updated]
			}
			return [halves.left, halves.right].compactMap { id in
				guard let clip = candidate.timelineClip(id: id) else { return nil }
				var updated = cutaway
				updated.id = clip.id
				updated.name = clip.name
				updated.customName = clip.customName
				updated.labelOrdinal = clip.labelOrdinal
				updated.start = clip.timelineStart
				updated.segments = clip.segments
				return updated
			}
		}
		candidate.synchronizeTracksToLegacyTimeline()
		self = candidate
		return freeze.id
	}

    mutating func splitClip(id: UUID, atTimelineTime playhead: ProjectTime) throws -> UUID {
        guard let index = primaryTimeline.firstIndex(where: { $0.id == id }),
              let start = startTime(of: id) else {
            throw ProjectTimelineError.clipNotFound
        }
        let offset = playhead - start
        let halves = try labeledSplit(at: index, offset: offset)
        primaryTimeline.replaceSubrange(index...index, with: [halves.0, halves.1])
        synchronizeLegacyTimelineToTracks()
        return halves.1.id
    }

    mutating func updateTimelineClip(id: UUID, segments: [SourceSegment]) throws {
        let selected = segments.filter { $0.duration.isPositive }
        guard !selected.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
        guard let index = primaryTimeline.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        primaryTimeline[index].segments = selected
        let updatedPrimaryDuration = primaryTimeline.reduce(.zero) { $0 + $1.duration }
        guard cutaways.allSatisfy({ $0.end <= updatedPrimaryDuration }) else {
            throw ProjectTimelineError.cutawayDoesNotFit
        }
        synchronizeLegacyTimelineToTracks()
    }

    mutating func updateCutaway(id: UUID, segments: [SourceSegment]) throws {
        let selected = segments.filter { $0.duration.isPositive }
        guard !selected.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
        guard let index = cutaways.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        if let trackIndex = tracks.firstIndex(where: { $0.isMagnetic && $0.clips.contains { $0.id == id } }),
           let clipIndex = tracks[trackIndex].clips.firstIndex(where: { $0.id == id }) {
            var candidate = self
            let oldTracks = tracks
            let clip = tracks[trackIndex].clips[clipIndex]
            let difference = selected.reduce(.zero) { $0 + $1.duration } - clip.duration
            candidate.cutaways[index].segments = selected
            candidate.tracks[trackIndex].clips[clipIndex].segments = selected
            for other in candidate.tracks[trackIndex].clips.indices where other != clipIndex && candidate.tracks[trackIndex].clips[other].timelineStart >= clip.timelineEnd {
                candidate.tracks[trackIndex].clips[other].timelineStart = candidate.tracks[trackIndex].clips[other].timelineStart + difference
            }
            if let linkedID = clip.linkedClipID {
                for audioTrack in candidate.tracks.indices {
                    if let audioClip = candidate.tracks[audioTrack].clips.firstIndex(where: { $0.id == linkedID }) {
                        candidate.tracks[audioTrack].clips[audioClip].segments = selected
                    }
                }
            }
            try candidate.finishTrackPositionChanges(from: oldTracks, movingVideo: true)
            candidate.ensureCutawayTracks()
            self = candidate
            return
        }
        let updatedEnd = cutaways[index].start + selected.reduce(.zero) { $0 + $1.duration }
        guard updatedEnd <= duration else { throw ProjectTimelineError.cutawayDoesNotFit }
        guard !cutaways.contains(where: { other in
            other.id != id && cutaways[index].start < other.end && other.start < updatedEnd
        }) else { throw ProjectTimelineError.cutawayOverlap }
        cutaways[index].segments = selected
        synchronizeLegacyTimelineToTracks()
    }

    mutating func renameTimelineClip(id: UUID, to customName: String) throws {
        guard let index = primaryTimeline.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let cleanName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw ProjectTimelineError.invalidName }
        guard isTimelineNameAvailable(cleanName, excluding: id) else {
            throw ProjectTimelineError.duplicateName
        }
        primaryTimeline[index].customName = cleanName
        synchronizeLegacyTimelineToTracks()
    }

    mutating func renameCutaway(id: UUID, to customName: String) throws {
        guard let index = cutaways.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let cleanName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw ProjectTimelineError.invalidName }
        guard isTimelineNameAvailable(cleanName, excluding: id) else {
            throw ProjectTimelineError.duplicateName
        }
        cutaways[index].customName = cleanName
        synchronizeLegacyTimelineToTracks()
    }

    mutating func removeClip(id: UUID) throws {
        guard let index = primaryTimeline.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        primaryTimeline.remove(at: index)
        synchronizeLegacyTimelineToTracks()
    }

    mutating func moveClip(id: UUID, to destination: Int) throws {
        guard let source = primaryTimeline.firstIndex(where: { $0.id == id }) else {
            throw ProjectTimelineError.clipNotFound
        }
        let clip = primaryTimeline.remove(at: source)
        let bounded = min(max(destination, 0), primaryTimeline.count)
        primaryTimeline.insert(clip, at: bounded)
        synchronizeLegacyTimelineToTracks()
    }

    mutating func synchronizeLegacyTimelineToTracks() {
        let existingVideo = tracks.first { $0.role == .primaryVideo }
        let existingAudio = tracks.first { $0.role == .primaryAudio }
        var videoClips: [TimelineClip] = []
        var audioClips: [TimelineClip] = existingAudio?.clips.filter { audio in
            audio.isIndependentAudio ||
                audio.linkedClipID.map { linked in
                    tracks.contains { $0.role == .additional && $0.kind == .video && $0.clips.contains { $0.id == linked } }
                } == true
        } ?? []
        var cursor = ProjectTime.zero

        for legacy in primaryTimeline {
            guard let source = asset(id: legacy.assetID) else { continue }
            if source.hasVideo {
                var video = existingVideo?.clips.first(where: { $0.id == legacy.id }) ?? legacy
                video.segments = legacy.segments
                video.timelineStart = cursor
                video.customName = legacy.customName
                video.labelOrdinal = legacy.labelOrdinal
                if source.hasAudio && (existingVideo?.clips.contains(where: { $0.id == legacy.id }) != true || video.linkedClipID != nil) {
                    var audio: TimelineClip
                    if let linkedID = video.linkedClipID,
                       let current = timelineClip(id: linkedID) {
                        audio = current
                    } else {
                        audio = TimelineClip(
                            assetID: legacy.assetID,
                            name: "\(legacy.displayName) Audio",
                            segments: legacy.segments,
                            timelineStart: cursor,
                            linkedClipID: video.id
                        )
                    }
                    audio.segments = legacy.segments
                    audio.timelineStart = cursor
                    audio.name = "\(legacy.displayName) Audio"
                    audio.linkedClipID = video.id
                    video.linkedClipID = audio.id
                    if let otherTrack = tracks.firstIndex(where: { $0.role == .additional && $0.clips.contains { $0.id == audio.id } }),
                       let otherClip = tracks[otherTrack].clips.firstIndex(where: { $0.id == audio.id }) {
                        tracks[otherTrack].clips[otherClip] = audio
                    } else {
                        audioClips.append(audio)
                    }
                }
                videoClips.append(video)
            } else if source.hasAudio {
                var audio = existingAudio?.clips.first(where: { $0.id == legacy.id }) ?? legacy
                audio.timelineStart = cursor
                audio.segments = legacy.segments
                audioClips.append(audio)
            }
            cursor = cursor + legacy.duration
        }

        let additional = tracks.filter { $0.role == .additional }
        var rebuilt: [TimelineTrack] = []
        if !videoClips.isEmpty || existingVideo?.effectDefaults.isEmpty == false {
            rebuilt.append(TimelineTrack(
                id: existingVideo?.id ?? UUID(),
                name: existingVideo?.name ?? "Primary Video",
                kind: .video,
                role: .primaryVideo,
                clips: videoClips,
                effectDefaults: existingVideo?.effectDefaults ?? [],
                mix: existingVideo?.mix ?? .neutral,
                isMuted: existingVideo?.isMuted ?? false
            ))
        }
        if !audioClips.isEmpty || existingAudio?.effectDefaults.isEmpty == false {
            rebuilt.append(TimelineTrack(
                id: existingAudio?.id ?? UUID(),
                name: existingAudio?.name ?? "Primary Audio",
                kind: .audio,
                role: .primaryAudio,
                clips: audioClips,
                effectDefaults: existingAudio?.effectDefaults ?? [],
                mix: existingAudio?.mix ?? .neutral,
                isMuted: existingAudio?.isMuted ?? false
            ))
        }
        tracks = rebuilt + additional
        ensureCutawayTracks()
        for index in primaryTimeline.indices {
            if let clip = tracks.flatMap(\.clips).first(where: { $0.id == primaryTimeline[index].id }) { primaryTimeline[index].timelineStart = clip.timelineStart }
        }
    }

    nonisolated mutating func ensureCutawayTracks() {
        // Legacy cutaways also need track entries, including audio, so mute and
        // track-based composition see the same material as the placement command.
        for cutaway in cutaways where asset(id: cutaway.assetID) != nil {
            var videoTrackIndex = tracks.firstIndex { $0.clips.contains { $0.id == cutaway.id } }
            let hadVideoEntry = videoTrackIndex != nil
            if videoTrackIndex == nil {
                let cutawayIDs = Set(cutaways.map(\.id))
                if let existing = tracks.firstIndex(where: { $0.role == .additional && $0.kind == .video && !$0.clips.isEmpty && $0.clips.allSatisfy { cutawayIDs.contains($0.id) } }) {
                    videoTrackIndex = existing
                } else {
                    let track = TimelineTrack(name: "Video \(tracks.filter { $0.kind == .video }.count + 1)", kind: .video)
                    tracks.append(track)
                    videoTrackIndex = tracks.count - 1
                }
                tracks[videoTrackIndex!].clips.append(TimelineClip(
                    id: cutaway.id, assetID: cutaway.assetID, name: cutaway.name,
                    segments: cutaway.segments, labelOrdinal: cutaway.labelOrdinal,
                    customName: cutaway.customName, timelineStart: cutaway.start
                ))
            }
            guard let videoTrackIndex,
                  let videoIndex = tracks[videoTrackIndex].clips.firstIndex(where: { $0.id == cutaway.id }) else { continue }
            tracks[videoTrackIndex].clips[videoIndex].segments = cutaway.segments
            tracks[videoTrackIndex].clips[videoIndex].timelineStart = cutaway.start
            if cutaway.audioMode == .sourceAudio, asset(id: cutaway.assetID)?.hasAudio == true {
                let linkedID = tracks[videoTrackIndex].clips[videoIndex].linkedClipID
                if let audioTrack = tracks.firstIndex(where: { track in
                    track.kind == .audio && track.clips.contains { clip in
                        clip.id == linkedID || (track.role == .additional && clip.linkedClipID == nil && !clip.isIndependentAudio && clip.assetID == cutaway.assetID && clip.timelineStart == cutaway.start && clip.segments == cutaway.segments)
                    }
                }), let audioIndex = tracks[audioTrack].clips.firstIndex(where: {
                    $0.id == linkedID || ($0.assetID == cutaway.assetID && $0.timelineStart == cutaway.start && $0.segments == cutaway.segments)
                }) {
                    tracks[videoTrackIndex].clips[videoIndex].linkedClipID = tracks[audioTrack].clips[audioIndex].id
                    tracks[audioTrack].clips[audioIndex].linkedClipID = cutaway.id
                    tracks[audioTrack].clips[audioIndex].segments = cutaway.segments
                    tracks[audioTrack].clips[audioIndex].timelineStart = cutaway.start
                } else if !hadVideoEntry || linkedID != nil {
                    let cutawayIDs = Set(cutaways.map(\.id))
                    let audioTrack: Int
                    if let existing = tracks.firstIndex(where: { $0.kind == .audio && $0.role == .additional && !$0.clips.isEmpty && $0.clips.allSatisfy { $0.linkedClipID.map(cutawayIDs.contains) == true } }) {
                        audioTrack = existing
                    } else {
                        let track = TimelineTrack(name: "Audio \(tracks.filter { $0.kind == .audio }.count + 1)", kind: .audio)
                        tracks.append(track)
                        audioTrack = tracks.count - 1
                    }
                    let audio = TimelineClip(assetID: cutaway.assetID, name: "\(cutaway.displayName) Audio", segments: cutaway.segments, timelineStart: cutaway.start, linkedClipID: cutaway.id)
                    tracks[audioTrack].clips.append(audio)
                    tracks[videoTrackIndex].clips[videoIndex].linkedClipID = audio.id
                }
            }
        }
    }

    private mutating func labelForInsertion(_ clip: TimelineClip) -> TimelineClip {
        guard automaticEntries(named: clip.name) > 0 || !isTimelineNameAvailable(clip.name) else {
            return clip
        }
        ensureInstanceLabels(named: clip.name)
        var labeled = clip
        labeled.labelOrdinal = nextAvailableLabelOrdinal(named: clip.name)
        return labeled
    }

    private mutating func labelForInsertion(_ cutaway: TimelineCutaway) -> TimelineCutaway {
        guard automaticEntries(named: cutaway.name) > 0 || !isTimelineNameAvailable(cutaway.name) else {
            return cutaway
        }
        ensureInstanceLabels(named: cutaway.name)
        var labeled = cutaway
        labeled.labelOrdinal = nextAvailableLabelOrdinal(named: cutaway.name)
        return labeled
    }

    private mutating func ensureInstanceLabels(named baseName: String) {
        var used = Set(allTimelineDisplayNames().map { $0.lowercased() })
        for index in primaryTimeline.indices where primaryTimeline[index].name == baseName &&
            primaryTimeline[index].customName == nil && primaryTimeline[index].labelOrdinal == nil {
            used.remove(primaryTimeline[index].displayName.lowercased())
            let ordinal = nextAvailableLabelOrdinal(named: baseName, usedNames: used)
            primaryTimeline[index].labelOrdinal = ordinal
            used.insert(primaryTimeline[index].displayName.lowercased())
        }
        for index in cutaways.indices where cutaways[index].name == baseName &&
            cutaways[index].customName == nil && cutaways[index].labelOrdinal == nil {
            used.remove(cutaways[index].displayName.lowercased())
            let ordinal = nextAvailableLabelOrdinal(named: baseName, usedNames: used)
            cutaways[index].labelOrdinal = ordinal
            used.insert(cutaways[index].displayName.lowercased())
        }
    }

    private func nextAvailableLabelOrdinal(named baseName: String) -> Int {
        nextAvailableLabelOrdinal(
            named: baseName,
            usedNames: Set(allTimelineDisplayNames().map { $0.lowercased() })
        )
    }

    private func nextAvailableLabelOrdinal(named baseName: String, usedNames: Set<String>) -> Int {
        var ordinal = 0
        while usedNames.contains("\(baseName) \(TimelineClip.letterLabel(for: ordinal))".lowercased()) {
            ordinal += 1
        }
        return ordinal
    }

    private func automaticEntries(named baseName: String) -> Int {
        primaryTimeline.filter { $0.name == baseName && $0.customName == nil }.count +
            cutaways.filter { $0.name == baseName && $0.customName == nil }.count
    }

    private func allTimelineDisplayNames(excluding id: UUID? = nil) -> [String] {
        primaryTimeline.filter { $0.id != id }.map(\.displayName) +
            cutaways.filter { $0.id != id }.map(\.displayName)
    }

    private func isTimelineNameAvailable(_ name: String, excluding id: UUID? = nil) -> Bool {
        !allTimelineDisplayNames(excluding: id).contains {
            $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }

    private mutating func labeledSplit(
        at index: Int,
        offset: ProjectTime
    ) throws -> (TimelineClip, TimelineClip) {
        let original = primaryTimeline[index]
        if let customName = original.customName {
            var halves = try split(original, at: offset)
            let used = Set(allTimelineDisplayNames(excluding: original.id).map { $0.lowercased() })
            halves.0.name = customName
            halves.0.customName = nil
            halves.0.labelOrdinal = nextAvailableLabelOrdinal(named: customName, usedNames: used)
            var usedWithLeft = used
            usedWithLeft.insert(halves.0.displayName.lowercased())
            halves.1.name = customName
            halves.1.customName = nil
            halves.1.labelOrdinal = nextAvailableLabelOrdinal(named: customName, usedNames: usedWithLeft)
            return halves
        }
        ensureInstanceLabels(named: original.name)
        let clip = primaryTimeline[index]
        var halves = try split(clip, at: offset)
        halves.0.labelOrdinal = clip.labelOrdinal
        halves.1.labelOrdinal = nextAvailableLabelOrdinal(named: clip.name)
        return halves
    }

    private mutating func resolveAutomaticFormat(from asset: MediaAssetRecord) {
        guard format.mode == .automatic, !format.isResolved,
              let width = asset.naturalWidth, let height = asset.naturalHeight else { return }
        let scale = asset.image == nil ? 1.0 : min(1.0, 8192.0 / Double(max(width, height)))
        format.width = asset.image == nil ? width : max(2, Int(Double(width) * scale) / 2 * 2)
        format.height = asset.image == nil ? height : max(2, Int(Double(height) * scale) / 2 * 2)
        format.frameRate = ProjectFormat.stableFrameRate(asset.frameRate ?? 30)
    }

    private func makeTimelineClip(asset: MediaAssetRecord, segments: [SourceSegment]?) throws -> TimelineClip {
        let selected = (segments ?? asset.sourceEdit).filter { $0.duration.isPositive }
        guard !selected.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
        var clip = TimelineClip(assetID: asset.id, name: asset.name, segments: selected)
        clip.imageAppearance = asset.image
        return clip
    }

    private func timelineDestination(
        at playhead: ProjectTime,
        allowsEnd: Bool
    ) throws -> (index: Int, clip: TimelineClip, offset: ProjectTime)? {
        guard playhead >= .zero, playhead < duration || (allowsEnd && playhead == duration) else {
            throw ProjectTimelineError.invalidPlayhead
        }
        var cursor = ProjectTime.zero
        for (index, clip) in primaryTimeline.enumerated() {
            let end = cursor + clip.duration
            if playhead < end || (playhead == end && index == primaryTimeline.count - 1) {
                return (index, clip, playhead - cursor)
            }
            cursor = end
        }
        return nil
    }

    private mutating func split(_ clip: TimelineClip, at offset: ProjectTime) throws -> (TimelineClip, TimelineClip) {
        guard offset > .zero, offset < clip.duration else {
            throw ProjectTimelineError.cannotSplitAtBoundary
        }
        var leftSegments: [SourceSegment] = []
        var rightSegments: [SourceSegment] = []
        var remaining = offset

        for segment in clip.segments {
            if remaining <= .zero {
                rightSegments.append(segment)
            } else if remaining >= segment.duration {
                leftSegments.append(segment)
                remaining = remaining - segment.duration
            } else {
                leftSegments.append(SourceSegment(sourceRange: ProjectTimeRange(
                    start: segment.sourceRange.start,
                    duration: remaining
                )))
                rightSegments.append(SourceSegment(sourceRange: ProjectTimeRange(
                    start: segment.sourceRange.start + remaining,
                    duration: segment.duration - remaining
                )))
                remaining = .zero
            }
        }
        guard !leftSegments.isEmpty, !rightSegments.isEmpty else {
            throw ProjectTimelineError.cannotSplitAtBoundary
        }
        var left = TimelineClip(assetID: clip.assetID, name: clip.name, segments: leftSegments, customName: clip.customName,
                                timelineStart: clip.timelineStart, audioSettings: clip.audioSettings)
        var right = TimelineClip(assetID: clip.assetID, name: clip.name, segments: rightSegments, customName: clip.customName,
                                 timelineStart: clip.timelineStart + offset, audioSettings: clip.audioSettings)
        let originalTrackID = tracks.first { $0.clips.contains { $0.id == clip.id } }?.id ?? clip.effectDefaultsTrackID
        left.effectDefaultsTrackID = originalTrackID
        right.effectDefaultsTrackID = originalTrackID
        left.imageAppearance = clip.imageAppearance
        right.imageAppearance = clip.imageAppearance
		left.captionParentID = clip.id
		right.captionParentID = clip.id
		left.filters = clip.filters
        right.filters = clip.filters
        left.isIndependentAudio = clip.isIndependentAudio
        right.isIndependentAudio = clip.isIndependentAudio
        // Splitting video retains the linked audio's own effects and track identity.
        if let linkedID = clip.linkedClipID,
           let audioTrack = tracks.firstIndex(where: { $0.kind == .audio && $0.clips.contains { $0.id == linkedID } }),
           let audioIndex = tracks[audioTrack].clips.firstIndex(where: { $0.id == linkedID }) {
            let originalAudio = tracks[audioTrack].clips[audioIndex]
            var leftAudio = originalAudio
            var rightAudio = originalAudio
            leftAudio.id = UUID()
            rightAudio.id = UUID()
			leftAudio.captionParentID = originalAudio.id
			rightAudio.captionParentID = originalAudio.id
            leftAudio.segments = leftSegments
            rightAudio.segments = rightSegments
            leftAudio.timelineStart = left.timelineStart
            rightAudio.timelineStart = right.timelineStart
            leftAudio.linkedClipID = left.id
            rightAudio.linkedClipID = right.id
            leftAudio.effectDefaultsTrackID = tracks[audioTrack].id
            rightAudio.effectDefaultsTrackID = tracks[audioTrack].id
            left.linkedClipID = leftAudio.id
            right.linkedClipID = rightAudio.id
            tracks[audioTrack].clips.replaceSubrange(audioIndex...audioIndex, with: [leftAudio, rightAudio])
        }
        return (left, right)
    }
}
