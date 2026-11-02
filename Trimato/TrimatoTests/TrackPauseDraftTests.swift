import Foundation
import Testing
@testable import Trimato

@MainActor
struct TrackPauseDraftTests {
    private func range(_ start: Double, _ end: Double) -> ProjectTimeRange {
        ProjectTimeRange(start: ProjectTime(seconds: start), duration: ProjectTime(seconds: end - start))
    }
    private func fixture(video: Bool = false, selection: ProjectTimeRange? = nil) -> TrackSilenceAnalysis {
        let assetID = UUID()
        let clip = TimelineClip(assetID: assetID, name: "Speech", segments: [SourceSegment(sourceRange: range(0, 10))])
        var later = clip; later.id = UUID(); later.timelineStart = ProjectTime(seconds: 12)
        let track = TimelineTrack(name: "Audio", kind: .audio, clips: [clip, later])
        var project = TrimatoProject(); project.tracks = [track]
        if video {
            var picture = clip; picture.id = UUID(); picture.linkedClipID = clip.id
            project.tracks.append(TimelineTrack(name: "Video", kind: .video, clips: [picture]))
            project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 24)
        }
        return TrackSilenceAnalysis(project: project, trackID: track.id,
            pauses: [range(1.125, 2.875), range(5, 7)], selection: selection)
    }
    private func drafts(_ analysis: TrackSilenceAnalysis, frames: Bool = false, milliseconds: Bool = true) -> [TrackPauseDraft] {
        analysis.pauses.enumerated().map {
            TrackPauseDraft(id: $0.offset, range: $0.element, project: analysis.project, frames: frames, milliseconds: milliseconds)
        }
    }

    @Test func correctedBoundariesDriveBothAudioAndLinkedVideo() throws {
        let analysis = fixture(video: true)
        var rows = drafts(analysis)
        rows[0].inText = "00:00:01.500"; rows[0].outText = "00:00:03.250"
        rows[1].included = false
        let reviewed = try analysis.reviewed(rows, frames: false, milliseconds: true)
        #expect(reviewed.pauses == [range(1.5, 3.25)])
        let edit = try reviewed.edit(including: [0], scope: .linkedTracks)
        #expect(edit.project.tracks[0].clips[0].segments.map(\.sourceRange) == edit.project.tracks[1].clips[0].segments.map(\.sourceRange))
        #expect(edit.map.removed == reviewed.pauses)
        #expect(analysis.pauses[0] == range(1.125, 2.875))
    }

    @Test func unchangedRoundedFieldsKeepOriginalPrecision() throws {
        let analysis = fixture()
        for frames in [false, true] {
            let reviewed = try analysis.reviewed(drafts(analysis, frames: frames, milliseconds: false), frames: frames, milliseconds: false)
            #expect(reviewed.pauses == analysis.pauses)
        }
    }

    @Test func rejectsReversedMalformedOutsideAndGapCrossingPoints() {
        let analysis = fixture()
        for (start, end) in [("00:00:03", "00:00:02"), ("invalid", "00:00:02"),
                             ("00:00:01", "00:00:23"), ("00:00:09", "00:00:13"),
                             ("00:00:13", "00:00:14")] {
            var rows = drafts(analysis)
            rows[0].inText = start; rows[0].outText = end
            #expect(throws: JumpToTimeError.self) { try analysis.reviewed(rows, frames: false, milliseconds: true) }
        }
    }

    @Test func markedSearchBoundsRemainBindingAfterEdits() throws {
        let analysis = fixture(selection: range(1, 8))
        var rows = drafts(analysis)
        rows[0].inText = "00:00:00.500"
        #expect(throws: JumpToTimeError.self) { try analysis.reviewed(rows, frames: false, milliseconds: true) }
        rows[0].inText = "00:00:01"
        #expect(try analysis.reviewed(rows, frames: false, milliseconds: true).selection == analysis.selection)
    }

    @Test func overlapIsRejectedUntilOnePauseIsUnchecked() throws {
        let analysis = fixture()
        var rows = drafts(analysis)
        rows[0].outText = "00:00:06"
        #expect(throws: JumpToTimeError.self) { try analysis.reviewed(rows, frames: false, milliseconds: true) }
        rows[1].included = false; rows[1].inText = "unfinished"
        #expect(try analysis.reviewed(rows, frames: false, milliseconds: true).pauses == [range(1.125, 6)])
    }

    @Test func frameInputAndTimecodeCorrectionsAlignToVideoFrames() throws {
        let analysis = fixture(video: true)
        var rows = drafts(analysis, frames: true)
        rows[0].inText = "36"; rows[0].outText = "72"
        #expect(try rows[0].range(in: analysis, frames: true, milliseconds: true) == range(1.5, 3))
        rows = drafts(analysis)
        rows[0].inText = "00:00:01.51"; rows[0].outText = "00:00:03.01"
        #expect(try rows[0].range(in: analysis, frames: false, milliseconds: true) == range(1.5, 3))
    }
}
