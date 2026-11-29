import Foundation

extension TrimatoProject {
    mutating func updateImage(editing: EditorSelection, settings: ImageAppearance, seconds: Double) throws {
        try StillImageRenderer.validate(seconds: seconds, settings: settings)
        let ranges = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: seconds)))]
        switch editing {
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
