import AppKit
import AVFoundation
import Testing
@testable import Trimato

@MainActor
@Suite(.serialized)
struct TrackSilenceTrimmingTests {
    private func time(_ seconds: Double) -> ProjectTime { ProjectTime(seconds: seconds) }
    private func range(_ start: Double, _ duration: Double) -> ProjectTimeRange {
        ProjectTimeRange(start: time(start), duration: time(duration))
    }
    private func fixture() -> (TrimatoProject, UUID, UUID) {
        let segments = [SourceSegment(sourceRange: range(2, 2)), SourceSegment(sourceRange: range(8, 4))]
        let asset = MediaAssetRecord(name: "Edited take", originalPath: "/tmp/edited.wav", duration: time(12),
            naturalWidth: 320, naturalHeight: 180, hasAudio: true, sourceEdit: segments)
        var audio = TimelineClip(assetID: asset.id, name: "Sound", segments: segments)
        var video = TimelineClip(assetID: asset.id, name: "Picture", segments: segments)
        audio.linkedClipID = video.id; video.linkedClipID = audio.id
        audio.filters = [ClipFilter(kind: .tone)]
        audio.audioSettings.gainDecibels = -3
        var later = audio
        later.id = UUID(); later.timelineStart = time(8); later.linkedClipID = nil
        let audioTrack = TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: [audio, later])
        let videoTrack = TimelineTrack(name: "Video", kind: .video, role: .primaryVideo, clips: [video])
        let voicer = TimelineTrack(name: "Voicer", kind: .audio, clips: [TimelineClip(assetID: asset.id,
            name: "Voicer", segments: [SourceSegment(sourceRange: range(0, 6))], timelineStart: time(1))])
        let captions = TimelineTrack(name: "Captions", kind: .captions, captionCues: [
            CaptionCue(start: time(0.5), end: time(4), text: "Crosses cut"),
            CaptionCue(start: time(1.2), end: time(1.8), text: "Inside cut"),
            CaptionCue(start: time(9), end: time(10), text: "Later")])
        let markers = TimelineTrack(name: "Markers", kind: .markers, markers: [
            TimelineMarker(index: 1, time: time(1.5), title: "In pause"),
            TimelineMarker(index: 2, time: time(9), title: "Later")])
        var project = TrimatoProject()
        project.media = [asset]; project.tracks = [videoTrack, audioTrack, voicer, captions, markers]
        project.targetDuration = time(16)
        project.synchronizeTracksToLegacyTimeline()
        return (project, audioTrack.id, videoTrack.id)
    }

    @Test func cutAcrossBoardJoinSkipsUnselectedMediaAndRetimesOtherTracksOnlyWhenChosen() throws {
        var (project, audioID, videoID) = fixture()
        let first = project.tracks[1].clips[0], last = project.tracks[1].clips[1]
        var middle = first
        middle.id = UUID(); middle.linkedClipID = nil
        middle.segments = [SourceSegment(sourceRange: range(4, 2))]
        middle.timelineStart = time(6)
        project.tracks[1].clips.append(middle)
        project.synchronizeTracksToLegacyTimeline()
        let board = try ClipsCuttingBoard(project: project, trackID: audioID, ids: [last.id, first.id])
        let map = SilenceTimeMap([range(5, 2)])
        let edit = try board.projectEdit(for: map, scope: .linkedTracks)
        #expect(edit.map.removed == [range(5, 1), range(8, 1)])
        #expect(edit.project.timelineClip(id: middle.id)?.segments == middle.segments)
        #expect(edit.project.timelineClip(id: middle.id)?.timelineStart == time(5))
        #expect(edit.project.timelineClip(id: last.id)?.segments.first?.sourceRange.start == time(3))
        #expect(edit.project.track(id: videoID)?.clips.first?.duration == time(5))
        #expect(edit.project.tracks[3] == project.tracks[3])
        let adjusted = try board.projectEdit(for: map, scope: .wholeProject)
        #expect(adjusted.project.tracks[3].captionCues.last?.start == time(7))
    }

    @Test func pauseInOneOverlappingMemberDoesNotTrimTheOtherMember() throws {
        var (project, audioID, _) = fixture()
        project.tracks[1].clips[1].timelineStart = time(3)
        let clips = project.tracks[1].sortedClips
        let board = try ClipsCuttingBoard(project: project, trackID: audioID, ids: Set(clips.map(\.id)))
        let edit = try board.projectEdit(for: SilenceTimeMap([range(7, 1)]), scope: .linkedTracks)
        #expect(edit.map.removed == [range(4, 1)])
        #expect(edit.project.timelineClip(id: clips[0].id)?.segments == clips[0].segments)
        #expect(edit.project.timelineClip(id: clips[1].id)?.duration == time(5))
    }

    @Test func timeMapMergesCutsAndMapsBoundariesAndGaps() {
        let map = SilenceTimeMap([range(4, 2), range(1, 1), range(1.5, 1)])
        #expect(map.removed == [range(1, 1.5), range(4, 2)])
        #expect(map.remap(time(-1)) == time(-1))
        #expect(map.remap(time(2)) == time(1))
        #expect(map.remap(time(6)) == time(2.5))
        #expect(map.retained(in: range(0, 8)) == [range(0, 1), range(2.5, 1.5), range(6, 2)])
    }

    @Test func linkedCutsRetainSourceEditsEffectsAndGapsWithoutMovingOtherTracks() throws {
        let (project, audioID, videoID) = fixture()
        let analysis = TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(1, 2), range(9, 1)])
        let edit = try analysis.edit(including: [0], scope: .linkedTracks)
        #expect(edit.affectedTrackIDs == [audioID, videoID])
        let audio = try #require(edit.project.track(id: audioID))
        let video = try #require(edit.project.track(id: videoID))
        #expect(audio.clips[0].segments.map(\.sourceRange) == [range(2, 1), range(9, 3)])
        #expect(video.clips[0].segments.map(\.sourceRange) == audio.clips[0].segments.map(\.sourceRange))
        #expect(audio.clips[0].id == project.track(id: audioID)?.clips[0].id)
        #expect(audio.clips[0].filters == project.track(id: audioID)?.clips[0].filters)
        #expect(audio.clips[0].audioSettings.gainDecibels == -3)
        #expect(audio.clips[1].timelineStart == time(6))
        #expect(audio.clips[1].timelineStart - audio.clips[0].timelineEnd == time(2))
        #expect(Array(edit.project.tracks.suffix(3)) == Array(project.tracks.suffix(3)))
        #expect(edit.project.targetDuration == project.targetDuration)
        #expect(analysis.project == project)
    }

    @Test func wholeProjectCutsAndShiftsVoicerCaptionsAndMarkers() throws {
        let (project, audioID, _) = fixture()
        let edit = try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(1, 2)])
            .edit(including: [0], scope: .wholeProject)
        let voice = edit.project.tracks[2].clips[0]
        #expect(voice.timelineStart == time(1))
        #expect(voice.segments.map(\.sourceRange) == [range(2, 4)])
        let captions = edit.project.tracks[3].captionCues
        #expect(captions.count == 2)
        #expect(captions[0].start == time(0.5) && captions[0].end == time(2))
        #expect(captions[1].start == time(7) && captions[1].end == time(8))
        #expect(edit.project.tracks[4].markers.map(\.time) == [time(1), time(7)])
        #expect(edit.project.targetDuration == time(14))
    }

    @Test func silentClipRemovalClearsLinksAndRejectsEmptyTrack() throws {
        let (project, audioID, videoID) = fixture()
        let edit = try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(0, 6)])
            .edit(including: [0], scope: .linkedTracks)
        #expect(edit.project.track(id: videoID)?.clips.isEmpty == true)
        #expect(edit.project.track(id: audioID)?.clips.count == 1)
        #expect(edit.project.track(id: audioID)?.clips[0].timelineStart == time(2))
        #expect(throws: TrackSilenceTrimError.self) {
            try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(0, 14)])
                .edit(including: [0], scope: .linkedTracks)
        }
    }

    @Test func primaryVideoFollowsEvenWithoutExplicitClipLinks() throws {
        var (project, audioID, videoID) = fixture()
        for i in project.tracks.indices {
            for j in project.tracks[i].clips.indices { project.tracks[i].clips[j].linkedClipID = nil }
        }
        let edit = try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(1, 2)])
            .edit(including: [0], scope: .linkedTracks)
        #expect(edit.affectedTrackIDs.contains(videoID))
        #expect(edit.project.track(id: videoID)?.clips[0].duration == time(4))
    }

    @Test func applicationIsOneUndoAndRejectsStalePreview() throws {
        let (project, audioID, _) = fixture()
        let edit = try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(1, 2)])
            .edit(including: [0], scope: .wholeProject)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager(); undo.groupsByEvent = false
        controller.installUndoManager(undo)
        undo.beginUndoGrouping()
        try controller.applyTrackSilenceTrim(edit)
        undo.endUndoGrouping()
        #expect(controller.project == edit.project)
        #expect(throws: TrackSilenceTrimError.self) { try controller.applyTrackSilenceTrim(edit) }
        undo.undo()
        #expect(controller.project == project)
        #expect(!undo.canUndo)
        undo.redo()
        #expect(controller.project == edit.project)
    }

    @Test func invalidTransitionAndItsPairedTransitionAreRemovedTogether() throws {
        var (project, audioID, videoID) = fixture()
        let bundle = UUID()
        project.transitions = [
            TimelineTransition(bundleID: bundle, trackID: audioID, edge: .intro, kind: .audio(.fade),
                duration: time(5), trailingClipID: project.track(id: audioID)?.clips[0].id),
            TimelineTransition(bundleID: bundle, trackID: videoID, edge: .intro, kind: .video(.fade),
                duration: time(5), trailingClipID: project.track(id: videoID)?.clips[0].id)]
        let edit = try TrackSilenceAnalysis(project: project, trackID: audioID, pauses: [range(1, 2)])
            .edit(including: [0], scope: .linkedTracks)
        #expect(edit.removedTransitionCount == 2)
        #expect(edit.project.transitions.isEmpty)
    }

    @Test func renderedPictureAndSoundRetainMatchingSections() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("take.mov")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=blue:s=320x180:r=24:d=4",
            "-f", "lavfi", "-i", "aevalsrc='if(between(t,1,3),0,0.2*sin(2*PI*220*t))':s=48000:d=4",
            "-c:v", "mpeg4", "-c:a", "pcm_s16le", "-shortest", source.path])
        let record = MediaAssetRecord(name: "Take", originalPath: source.path, duration: time(4),
            naturalWidth: 320, naturalHeight: 180, hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: range(0, 4))])
        var project = TrimatoProject(); project.media = [record]
        project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 24)
        _ = try project.append(asset: record)
        let audio = try #require(project.tracks.first { $0.kind == .audio })
        let analysis = try await TrackSilenceTrimmer.analyze(project: project, trackID: audio.id,
            urls: [record.id: source], selection: nil, settings: SilenceTrimSettings())
        try #require(analysis.pauses.count == 1)
        for pause in analysis.pauses {
            #expect(abs(pause.start.seconds * 24 - (pause.start.seconds * 24).rounded()) < 0.001)
            #expect(abs(pause.end.seconds * 24 - (pause.end.seconds * 24).rounded()) < 0.001)
        }
        let edit = try analysis.edit(including: [0], scope: .linkedTracks)
        let result = try await ProjectCompositionBuilder.build(project: edit.project, mediaURLs: [record.id: source])
        defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
        let picture = try #require(try await result.composition.loadTracks(withMediaType: .video).first)
        let sound = try #require(try await result.composition.loadTracks(withMediaType: .audio).first)
        let pictureSegments = try await picture.load(.segments).filter { !$0.isEmpty }
        let soundSegments = try await sound.load(.segments).filter { !$0.isEmpty }
        #expect(pictureSegments.count == 2)
        let editedAudio = try #require(edit.project.tracks.first { $0.kind == .audio }?.clips.first)
        let editedVideo = try #require(edit.project.tracks.first { $0.kind == .video }?.clips.first)
        #expect(editedAudio.segments.map(\.sourceRange) == editedVideo.segments.map(\.sourceRange))
        // Audio may be pre-rendered into one file; picture retains separate source segments.
        let pictureDuration = pictureSegments.reduce(0.0) { $0 + $1.timeMapping.target.duration.seconds }
        let soundDuration = soundSegments.reduce(0.0) { $0 + $1.timeMapping.target.duration.seconds }
        #expect(abs(pictureDuration - soundDuration) < 0.0001)
        let output = directory.appendingPathComponent("preview.m4a")
        let export = try #require(AVAssetExportSession(asset: result.playbackAsset, presetName: AVAssetExportPresetAppleM4A))
        export.audioMix = result.audioMix
        try await export.export(to: output, as: .m4a)
        let helper = AudioEditorRevisionTests()
        let samples = try await helper.samples(output)
        #expect(helper.power(samples, start: 0.1, end: 0.8) > 0.001)
        #expect(helper.power(samples, start: 1.4, end: 1.9) > 0.001)
        #expect(abs(Double(samples.count) / 48000 - edit.project.duration.seconds) < 0.05)
    }

    @Test func analysisCanRemoveAWholeSilentClipAndHonorsCancellation() async throws {
        let url = try AudioEditorRevisionTests().fixture(duration: 4) { t in
            t < 2 ? 0 : Float(0.2 * sin(2 * .pi * 220 * t))
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = MediaAssetRecord(name: "Silent then speech", originalPath: url.path, duration: time(4),
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: range(0, 4))])
        let quiet = TimelineClip(assetID: asset.id, name: "Quiet", segments: [SourceSegment(sourceRange: range(0, 2))])
        let speech = TimelineClip(assetID: asset.id, name: "Speech", segments: [SourceSegment(sourceRange: range(2, 2))], timelineStart: time(2))
        let track = TimelineTrack(name: "Audio", kind: .audio, clips: [quiet, speech])
        var project = TrimatoProject(); project.media = [asset]; project.tracks = [track]
        let result = try await TrackSilenceTrimmer.analyze(project: project, trackID: track.id,
            urls: [asset.id: url], selection: nil, settings: SilenceTrimSettings())
        #expect(result.pauses == [range(0, 2)])
        let edit = try result.edit(including: [0], scope: .linkedTracks)
        #expect(edit.project.track(id: track.id)?.clips.map(\.id) == [speech.id])
        #expect(edit.project.track(id: track.id)?.clips[0].timelineStart == .zero)
        let task = Task { try await TrackSilenceTrimmer.analyze(project: project, trackID: track.id,
            urls: [asset.id: url], selection: nil, settings: SilenceTrimSettings()) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled analysis produced a result") }
        catch { #expect(error is CancellationError) }
    }

    @Test func analysisUsesEditedSectionsAndProtectsOverlappingSpeech() async throws {
        let url = try AudioEditorRevisionTests().fixture(duration: 4) { t in
            t >= 1 && t < 3 ? 0 : Float(0.2 * sin(2 * .pi * 220 * t))
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = MediaAssetRecord(name: "Speech", originalPath: url.path, duration: time(4), hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: range(0, 4))])
        let first = TimelineClip(assetID: asset.id, name: "First", segments: asset.sourceEdit)
        let overlap = TimelineClip(assetID: asset.id, name: "Speech overlap", segments: [SourceSegment(sourceRange: range(0, 1))], timelineStart: time(1.5))
        let edited = TimelineClip(assetID: asset.id, name: "Already edited", segments: [SourceSegment(sourceRange: range(0, 1)), SourceSegment(sourceRange: range(3, 1))], timelineStart: time(6))
        let track = TimelineTrack(name: "Audio", kind: .audio, clips: [first, overlap, edited])
        var project = TrimatoProject(); project.media = [asset]; project.tracks = [track]
        let result = try await TrackSilenceTrimmer.analyze(project: project, trackID: track.id,
            urls: [asset.id: url], selection: nil, settings: SilenceTrimSettings())
        #expect(result.pauses.count == 2)
        #expect(result.pauses.allSatisfy { $0.end <= time(1.5) || $0.start >= time(2.5) })
        #expect(result.pauses.allSatisfy { $0.start >= time(1) && $0.end <= time(3) })
        let selected = try await TrackSilenceTrimmer.analyze(project: project, trackID: track.id,
            urls: [asset.id: url], selection: range(6, 2), settings: SilenceTrimSettings())
        #expect(selected.pauses.isEmpty)
        let cut = try result.edit(including: Set(result.pauses.indices), scope: .linkedTracks)
        #expect(cut.project.track(id: track.id)?.clips.last?.segments == edited.segments)
    }
}
