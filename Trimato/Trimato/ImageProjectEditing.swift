import Foundation

extension TrimatoProject {
    mutating func updateImage(editing: EditorSelection, settings: ImageAppearance, seconds: Double) throws {
        try StillImageRenderer.validate(seconds: seconds, settings: settings)
        let ranges = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: seconds)))]
        switch editing {
        case .asset(let id):
            guard let index = media.firstIndex(where: { $0.id == id }), media[index].image != nil else { throw ProjectTimelineError.sourceAssetNotFound }
            // Existing placements keep their own appearance when source defaults change.
            for ti in tracks.indices {
                for ci in tracks[ti].clips.indices where tracks[ti].clips[ci].assetID == id && tracks[ti].clips[ci].imageAppearance == nil {
                    tracks[ti].clips[ci].imageAppearance = media[index].image
                }
            }
            media[index].image = settings; media[index].duration = ProjectTime(seconds: seconds); media[index].sourceEdit = ranges
        case .timelineClip(let id), .cutaway(let id):
            guard let clip = timelineClip(id: id), asset(id: clip.assetID)?.image != nil else { throw ProjectTimelineError.clipNotFound }
            try updateTrackClip(id: id, segments: ranges)
            for ti in tracks.indices {
                if let ci = tracks[ti].clips.firstIndex(where: { $0.id == id }) { tracks[ti].clips[ci].imageAppearance = settings }
            }
            if let ci = primaryTimeline.firstIndex(where: { $0.id == id }) { primaryTimeline[ci].imageAppearance = settings }
        default: throw ProjectTimelineError.clipNotFound
        }
    }
}
