import Foundation

/// Keeps the edit target separate from clip-local source ranges and project time.
nonisolated enum CuttingBoardScope: Equatable, Sendable {
    case clip(UUID)
    case selectedClips(trackID: UUID, clipIDs: Set<UUID>)
    case track(UUID)
}

nonisolated enum TrackEffectsError: LocalizedError {
    case projectChanged, incompatibleEffect, duplicateEffect
    var errorDescription: String? {
        switch self {
        case .projectChanged: "The project changed. Close and reopen the Track Cutting Board before applying effects."
        case .incompatibleEffect: "Choose effects that match the track’s audio or video type."
        case .duplicateEffect: "Keep one track setting for each effect."
        }
    }
}

extension AudioClipSettings {
    /// Leave clip gain and recorded-voice processing intact when replacing EQ.
    mutating func clearEqualizer() {
        let gain = gainDecibels
        let savedVoice = voice
        self = .neutral
        gainDecibels = gain
        voice = savedVoice
    }
}

extension TimelineClip {
    mutating func applyTrackFilters(_ incoming: [ClipFilter], removing: Set<ClipFilterKind> = []) {
        let replacements = Set(incoming.map(\.kind)).union(removing)
        if replacements.contains(.tone) { audioSettings.clearEqualizer() }
        let oldIDs = Dictionary(filters.map { ($0.kind, $0.id) }, uniquingKeysWith: { first, _ in first })
        // Replace in place so unrelated processing retains its order.
        var remaining = incoming
        filters = filters.compactMap { old in
            guard replacements.contains(old.kind) else { return old }
            guard let index = remaining.firstIndex(where: { $0.kind == old.kind }) else { return nil }
            var replacement = remaining.remove(at: index)
            replacement.id = old.id
            return replacement
        }
        filters += remaining.map { filter in
            var copy = filter
            copy.id = oldIDs[filter.kind] ?? UUID()
            return copy
        }
    }
}

extension TrimatoProject {
    mutating func setTrackEffects(trackID: UUID, filters: [ClipFilter], applying kinds: Set<ClipFilterKind>, selectedIDs: Set<UUID>? = nil) throws {
        guard let index = tracks.firstIndex(where: { $0.id == trackID }) else { throw ProjectTimelineError.trackNotFound }
        guard tracks[index].kind == .audio || tracks[index].kind == .video,
              filters.allSatisfy({ $0.kind.isAudio == (tracks[index].kind == .audio) }) else {
            throw TrackEffectsError.incompatibleEffect
        }
        guard Set(filters.map(\.kind)).count == filters.count else { throw TrackEffectsError.duplicateEffect }
        for filter in filters { try filter.validate() }
        let incoming = filters.filter { kinds.contains($0.kind) }
        let removed = kinds.subtracting(filters.map(\.kind))
        for clip in tracks[index].clips.indices where selectedIDs?.contains(tracks[index].clips[clip].id) ?? true {
            tracks[index].clips[clip].applyTrackFilters(incoming, removing: removed)
            if selectedIDs == nil { tracks[index].clips[clip].effectDefaultsTrackID = trackID }
        }
        if selectedIDs == nil { tracks[index].effectDefaults = filters }
        synchronizeTracksToLegacyTimeline()
    }

    /// Run once at the transaction boundary, after placement has assigned source effects.
    /// Undo/redo restores snapshots directly and deliberately bypasses inheritance.
    mutating func inheritTrackEffects(from previous: TrimatoProject) {
        let oldTracks = Dictionary(previous.tracks.flatMap { track in track.clips.map { ($0.id, track.id) } },
                                   uniquingKeysWith: { first, _ in first })
        for trackIndex in tracks.indices {
            let trackID = tracks[trackIndex].id
            let defaults = tracks[trackIndex].effectDefaults
            for clipIndex in tracks[trackIndex].clips.indices {
                let clip = tracks[trackIndex].clips[clipIndex]
                if let oldTrack = oldTracks[clip.id] {
                    guard oldTrack != trackID else { continue }
                } else if clip.effectDefaultsTrackID == trackID {
                    // A split carries its original track identity and individual effects.
                    continue
                }
                tracks[trackIndex].clips[clipIndex].applyTrackFilters(defaults)
                tracks[trackIndex].clips[clipIndex].effectDefaultsTrackID = trackID
            }
        }
        synchronizeTracksToLegacyTimeline()
    }

    /// A temporary project retains absolute clip positions, gaps and track transitions.
    func cuttingBoardPreview(trackID: UUID) throws -> TrimatoProject {
        guard let track = track(id: trackID) else { throw ProjectTimelineError.trackNotFound }
        var preview = self
        var auditionTrack = track
        auditionTrack.isMuted = false
        // Video and its sound are separate timeline tracks. Retain associated
        // audio tracks as authored, including their timing, mix and transitions.
        let videoIDs = Set(track.clips.map(\.id))
        let linkedIDs = Set(track.clips.compactMap(\.linkedClipID))
        let associatedAudio = track.kind == .video ? tracks.filter { candidate in
            candidate.kind == .audio && (
                (track.role == .primaryVideo && candidate.role == .primaryAudio) ||
                candidate.clips.contains { clip in
                    linkedIDs.contains(clip.id) || clip.linkedClipID.map(videoIDs.contains) == true
                })
        } : []
        preview.tracks = [auditionTrack] + associatedAudio
        let previewTrackIDs = Set(preview.tracks.map(\.id))
        preview.cutaways = []
        preview.transitions = transitions.filter { previewTrackIDs.contains($0.trackID) }
        preview.targetDuration = nil
        preview.synchronizeTracksToLegacyTimeline()
        return preview
    }
}
