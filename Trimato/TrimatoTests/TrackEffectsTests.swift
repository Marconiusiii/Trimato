import AppKit
import AVFoundation
import Testing
@testable import Trimato

@MainActor
@Suite(.serialized)
struct TrackEffectsTests {
    private func asset(video: Bool = false) -> MediaAssetRecord {
        MediaAssetRecord(name: "Take", originalPath: "/tmp/track-effects.wav", duration: ProjectTime(seconds: 4),
            naturalWidth: video ? 640 : nil, naturalHeight: video ? 480 : nil, hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 4)))])
    }

    private func fixture() throws -> (TrimatoProject, UUID, UUID, MediaAssetRecord) {
        var project = TrimatoProject()
        let source = asset()
        project.media = [source]
        let id = try project.append(asset: source)
        let trackID = try #require(project.tracks.first?.id)
        return (project, trackID, id, source)
    }

    private func eq(_ bass: Double) -> ClipFilter {
        var filter = ClipFilter(kind: .tone)
        filter.values["low"] = bass
        return filter
    }

    @Test func selectedEffectsChangeOnlyGroupMembersAndUndoTogether() throws {
        var (project, trackID, first, source) = try fixture()
        let middle = try project.append(asset: source)
        let last = try project.append(asset: source)
        let noise = ClipFilter(kind: .backgroundNoise)
        try project.setClipEffects(id: last, audio: nil, filters: [noise])
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)),
            selectedIDs: [last, first])
        undo.beginUndoGrouping()
        try session.commit(eq(5))
        undo.endUndoGrouping()
        let edited = controller.project
        #expect(edited.timelineClip(id: first)?.filters.first?.value("low") == 5)
        #expect(edited.timelineClip(id: last)?.filters.contains(noise) == true)
        #expect(edited.timelineClip(id: last)?.filters.last?.value("low") == 5)
        #expect(edited.timelineClip(id: middle) == project.timelineClip(id: middle))
        #expect(edited.track(id: trackID)?.effectDefaults == [])
        #expect(session.filters.map(\.kind) == [.tone])
        undo.undo()
        #expect(controller.project == project)
        #expect(!undo.canUndo)
    }

    @Test func defaultsRoundTripAndOlderTracksDecodeWithoutThem() throws {
        var (project, trackID, _, _) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(4)], applying: [.tone])
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(TrimatoProject.self, from: data) == project)
        let trackData = try JSONEncoder().encode(try #require(project.track(id: trackID)))
        var legacy = try #require(JSONSerialization.jsonObject(with: trackData) as? [String: Any])
        legacy.removeValue(forKey: "effectDefaults")
        let oldTrack = try JSONDecoder().decode(TimelineTrack.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(oldTrack.effectDefaults.isEmpty)
    }

    @Test func changingOneEffectPreservesOtherClipOverridesAndIdentity() throws {
        var (project, trackID, id, _) = try fixture()
        let noise = ClipFilter(kind: .backgroundNoise)
        try project.setTrackEffects(trackID: trackID, filters: [eq(4), noise], applying: [.tone, .backgroundNoise])
        var filters = try #require(project.timelineClip(id: id)).filters
        let eqID = filters[0].id
        filters[0].values["low"] = -5
        filters[1].values["amount"] = 2
        var audio = AudioClipSettings.neutral
        audio.gainDecibels = -3
        audio.voice = VoiceAdjustment(evenOut: true)
        try project.setClipEffects(id: id, audio: audio, filters: filters)
        try project.setTrackEffects(trackID: trackID, filters: [eq(6), noise], applying: [.tone])
        let clip = try #require(project.timelineClip(id: id))
        #expect(clip.filters[0].value("low") == 6)
        #expect(clip.filters[0].id == eqID)
        #expect(clip.filters[1].value("amount") == 2)
        #expect(clip.audioSettings == audio)
        #expect(clip.id == id)
        #expect(clip.timelineStart == .zero)
    }

    @Test func applicationAndUndoRestoreBothDefaultsAndClipSettings() throws {
        let (project, trackID, id, _) = try fixture()
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)))
        session.set(eq(5))
        #expect(controller.project == project)
        undo.beginUndoGrouping()
        try session.apply()
        undo.endUndoGrouping()
        let applied = controller.project
        #expect(applied.timelineClip(id: id)?.filters.first?.value("low") == 5)
        #expect(applied.track(id: trackID)?.effectDefaults.first?.value("low") == 5)
        undo.undo()
        #expect(controller.project == project)
        undo.redo()
        #expect(controller.project == applied)
    }

    @Test func removalHasDescriptiveUndoAndRestoresClipOverrides() throws {
        var (project, trackID, clipID, _) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(5)], applying: [.tone])
        var filters = try #require(project.timelineClip(id: clipID)).filters
        filters[0].values["low"] = -3
        try project.setClipEffects(id: clipID, audio: nil, filters: filters)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)))
        let filter = try #require(session.filters.first)
        undo.beginUndoGrouping()
        try session.commitRemoval(filter)
        undo.endUndoGrouping()
        #expect(undo.undoActionName == "Remove \(filter.kind.title)")
        #expect(controller.project.track(id: trackID)?.effectDefaults.isEmpty == true)
        #expect(controller.project.timelineClip(id: clipID)?.filters.isEmpty == true)
        undo.undo()
        #expect(controller.project == project)
        undo.redo()
        #expect(controller.project.timelineClip(id: clipID)?.filters.isEmpty == true)
    }

    @Test func placementReceivesDefaultsAfterSourceSettingsAndUndoRestoresExactly() throws {
        var (project, trackID, _, source) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(5)], applying: [.tone])
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        var sourceAudio = AudioClipSettings.neutral
        sourceAudio.lowGainDecibels = -3
        sourceAudio.gainDecibels = -2
        undo.beginUndoGrouping()
        let id = try controller.placeThrowing(.append, editing: .asset(source.id), segments: source.sourceEdit,
            onTrack: trackID, audioSettings: sourceAudio, filters: [eq(-4), ClipFilter(kind: .backgroundNoise)], announcesConfirmation: false)
        undo.endUndoGrouping()
        let placed = controller.project
        let clip = try #require(placed.timelineClip(id: id))
        #expect(clip.filters.first { $0.kind == .tone }?.value("low") == 5)
        #expect(clip.filters.contains { $0.kind == .backgroundNoise })
        #expect(clip.audioSettings.lowGainDecibels == 0)
        #expect(clip.audioSettings.gainDecibels == -2)
        undo.undo()
        #expect(controller.project == project)
        undo.redo()
        #expect(controller.project == placed)
    }

    @Test func splitPreservesOverrideAndDuplicateReceivesDefaults() throws {
        var (project, trackID, id, _) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(5)], applying: [.tone])
        try project.setClipEffects(id: id, audio: nil, filters: [eq(-4)])
        let before = project
        let secondID = try project.splitClip(id: id, atTimelineTime: ProjectTime(seconds: 2))
        project.inheritTrackEffects(from: before)
        #expect(project.tracks[0].clips.allSatisfy { $0.filters.first?.value("low") == -4 })
        let beforeCopy = project
        let copiedID = try project.duplicateTrackClip(id: secondID, after: secondID)
        project.inheritTrackEffects(from: beforeCopy)
        #expect(project.timelineClip(id: copiedID)?.filters.first?.value("low") == 5)
        #expect(project.timelineClip(id: secondID)?.filters.first?.value("low") == -4)
    }

    @Test func primaryTrackReconstructionRetainsDefaultsAndMix() throws {
        var (project, trackID, _, source) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(5)], applying: [.tone])
        project.tracks[0].mix.volumeDB = -4
        let before = project
        let id = try project.append(asset: source)
        project.inheritTrackEffects(from: before)
        #expect(project.track(id: trackID)?.effectDefaults == before.track(id: trackID)?.effectDefaults)
        #expect(project.track(id: trackID)?.mix.volumeDB == -4)
        #expect(project.timelineClip(id: id)?.filters.first?.value("low") == 5)
    }

    @Test func draftPreviewPreservesGapsAndDoesNotFlattenClips() throws {
        var (project, _, _, source) = try fixture()
        let trackID = project.createTrack(kind: .audio, name: "Music")
        let id = try project.append(asset: source, toTrack: trackID)
        let index = try #require(project.tracks.firstIndex { $0.id == trackID })
        project.tracks[index].clips[0].timelineStart = ProjectTime(seconds: 8)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)))
        session.set(eq(3))
        let preview = try session.previewProject()
        #expect(preview.tracks.count == 1)
        #expect(preview.timelineClip(id: id)?.timelineStart == ProjectTime(seconds: 8))
        #expect(preview.duration == ProjectTime(seconds: 12))
        #expect(controller.project == project)
        #expect(!controller.document.hasUnsavedChanges)
    }

    @Test func trackPreviewEditPointsIncludeGapsAndExcludeOtherTracks() throws {
        var (project, _, _, source) = try fixture()
        let trackID = project.createTrack(kind: .audio, name: "Music")
        _ = try project.append(asset: source, toTrack: trackID)
        _ = try project.append(asset: source, toTrack: trackID)
        let index = try #require(project.tracks.firstIndex { $0.id == trackID })
        project.tracks[index].clips[0].timelineStart = ProjectTime(seconds: 8)
        project.tracks[index].clips[1].timelineStart = ProjectTime(seconds: 16)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let session = TrackEffectsSession(controller: controller, track: project.tracks[index])
        session.set(eq(3))
        let preview = try session.previewProject()
        let points = ProjectPlayerViewModel.editPoints(in: preview, trackID: trackID)
        #expect(points.map(\.time.seconds) == [0, 8, 12, 16, 20])
        #expect(points.filter { $0.hasAudio }.count == 4)
        #expect(points.first { $0.time.seconds == 8 }?.spokenName == "Audio edit point: Take")
        let displayedBoundaries = ProjectPlayerViewModel.editPoints(in: session.baseline, trackID: trackID)
            .filter { $0.hasAudio || $0.hasVideo }.map(\.time)
        #expect(displayedBoundaries == points.filter { $0.hasAudio || $0.hasVideo }.map(\.time))
    }

    @Test func staleSessionAndIncompatibleEffectsCannotPartiallyApply() throws {
        let (project, trackID, _, _) = try fixture()
        let controller = ProjectController(document: ProjectDocument(project: project))
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)))
        session.set(eq(3))
        controller.addTrack(kind: .audio, name: "New")
        let changed = controller.project
        #expect(throws: TrackEffectsError.self) { try session.apply() }
        #expect(controller.project == changed)
        #expect(throws: TrackEffectsError.self) {
            try controller.applyTrackEffects(trackID: trackID, filters: [ClipFilter(kind: .sharpen)], applying: [.sharpen], expectedProject: changed)
        }
        #expect(controller.project == changed)
    }

    @Test func removingAnEffectPreservesUnrelatedEffects() throws {
        var (project, trackID, id, _) = try fixture()
        try project.setTrackEffects(trackID: trackID, filters: [eq(5)], applying: [.tone])
        let noise = ClipFilter(kind: .backgroundNoise)
        try project.setClipEffects(id: id, audio: nil, filters: [eq(-4), noise])
        try project.setTrackEffects(trackID: trackID, filters: [], applying: [.tone])
        #expect(project.timelineClip(id: id)?.filters == [noise])
        #expect(project.track(id: trackID)?.effectDefaults.isEmpty == true)
    }
    @Test func linkedAudioSplitRetainsIndividualEffects() throws {
        var project = TrimatoProject()
        let source = asset(video: true)
        project.media = [source]
        let id = try project.append(asset: source)
        let audioTrack = try #require(project.tracks.first { $0.kind == .audio })
        let audioID = try #require(audioTrack.clips.first?.id)
        try project.setTrackEffects(trackID: audioTrack.id, filters: [eq(5)], applying: [.tone])
        try project.setClipEffects(id: audioID, audio: nil, filters: [eq(-4)])
        let before = project
        _ = try project.splitClip(id: id, atTimelineTime: ProjectTime(seconds: 2))
        project.inheritTrackEffects(from: before)
        let splitAudio = try #require(project.track(id: audioTrack.id)).clips
        #expect(splitAudio.count == 2)
        #expect(splitAudio.allSatisfy { $0.filters.first?.value("low") == -4 })
        #expect(splitAudio.allSatisfy { audio in project.tracks.contains { $0.kind == .video && $0.clips.contains { $0.linkedClipID == audio.id } } })
    }

    @Test func movingBetweenTracksInheritsDestinationButMovingWithinTrackPreservesOverride() throws {
        var (project, _, id, source) = try fixture()
        let destination = project.createTrack(kind: .audio, name: "Destination")
        let target = try project.append(asset: source, toTrack: destination)
        project.tracks[1].magnetic = true
        try project.setTrackEffects(trackID: destination, filters: [eq(7)], applying: [.tone])
        try project.setClipEffects(id: id, audio: nil, filters: [eq(-4), ClipFilter(kind: .backgroundNoise)])
        let before = project
        try project.moveTrackClip(id: id, to: .end, targetID: target, destinationTrackID: destination)
        project.inheritTrackEffects(from: before)
        #expect(project.timelineClip(id: id)?.filters.first?.value("low") == 7)
        #expect(project.timelineClip(id: id)?.filters.count == 2)
        try project.setClipEffects(id: id, audio: nil, filters: [eq(-3)])
        let beforeReorder = project
        try project.moveTrackClip(id: id, to: .start, targetID: target, destinationTrackID: destination)
        project.inheritTrackEffects(from: beforeReorder)
        #expect(project.timelineClip(id: id)?.filters.first?.value("low") == -3)
    }

    @Test func generatorsAndRecordingsReceiveTrackDefaults() throws {
        var project = TrimatoProject()
        var record = asset()
        record.recordingPurpose = .voiceOver
        _ = project.putRecording(record, at: .zero)
        let trackID = try #require(project.tracks.first?.id)
        try project.setTrackEffects(trackID: trackID, filters: [eq(3)], applying: [.tone])
        let controller = ProjectController(document: ProjectDocument(project: project))
        record.id = UUID()
        try controller.addProjectRecording(asset: record, at: ProjectTime(seconds: 4), cue: nil, ducking: DescriptionDucking())
        #expect(controller.project.track(id: trackID)?.clips.count == 2)
        #expect(controller.project.track(id: trackID)?.clips.allSatisfy { $0.filters.first?.value("low") == 3 } == true)
        var generator = GeneratorDefinition()
        generator.kind = .silence
        try controller.placeGenerator(generator, placement: .append, at: .zero, trackID: trackID,
            newTrackName: "", expectedProject: controller.project)
        #expect(controller.project.track(id: trackID)?.clips.count == 3)
        #expect(controller.project.track(id: trackID)?.clips.last?.filters.first?.value("low") == 3)
    }

    @Test func quitAppliesParameterDraftBeforeTrackDraft() async throws {
        let (project, trackID, id, _) = try fixture()
        let controller = ProjectController(document: ProjectDocument(project: project))
        let session = TrackEffectsSession(controller: controller, track: try #require(project.track(id: trackID)))
        var closed = false
        session.registerQuitDraft { closed = true }
        defer { session.unregisterQuitDraft() }
        controller.quitEdits.register(UUID(), entry: .init(priority: 0, hasChanges: { true }, validate: {}, apply: { session.set(eq(6)) }))
        try await controller.quitEdits.apply()
        #expect(closed)
        #expect(controller.project.timelineClip(id: id)?.filters.first?.value("low") == 6)
    }

    @Test func legacyEqualizerKeepsItsProcessingOrderInPreviewAndExportPreparation() async throws {
        let helper = AudioEditorRevisionTests()
        let url = try helper.fixture { time in Float(0.12 * sin(2 * .pi * 180 * time) + 0.03 * sin(2 * .pi * 3500 * time)) }
        defer { try? FileManager.default.removeItem(at: url) }
        var audio = AudioClipSettings.neutral
        audio.lowGainDecibels = 5
        audio.gainDecibels = -2
        let filters = [eq(-2), ClipFilter(kind: .evenVolume)]
        let normalized = ClipPlacementCommandContext.mainEqualizer(audio: audio, filters: filters)
        let segments = [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 0.5), duration: ProjectTime(seconds: 1)))]
        let original = try await ClipFilterRenderer.render(source: url, filters: filters, audio: true, duration: 2, segments: segments, audioSettings: audio)
        let migrated = try await ClipFilterRenderer.render(source: url, filters: normalized.1, audio: true, duration: 2, segments: segments, audioSettings: normalized.0)
        defer { for output in [original, migrated] { try? FileManager.default.removeItem(at: output) } }
        let a = try await helper.samples(original)
        let b = try await helper.samples(migrated)
        #expect(a.count == b.count)
        #expect(zip(a, b).allSatisfy { abs($0 - $1) < 0.00001 })
        var project = TrimatoProject()
        var record = asset()
        record.originalPath = url.path
        record.duration = ProjectTime(seconds: 2)
        record.sourceEdit = segments
        project.media = [record]
        let id = try project.append(asset: record)
        try project.setClipEffects(id: id, audio: normalized.0, filters: normalized.1)
        let (prepared, _, outputs) = try await ClipFilterRenderer.prepare(project: project, urls: [record.id: url])
        defer { for output in outputs { try? FileManager.default.removeItem(at: output) } }
        #expect(prepared.timelineClip(id: id)?.audioSettings == audio)
        #expect(prepared.timelineClip(id: id)?.segments == segments)
        #expect(prepared.timelineClip(id: id)?.filters == filters)
    }

    @Test func trackMarkedPlaybackUsesClipBoundsWithoutEnablingMixerLoop() async throws {
        let helper = AudioEditorRevisionTests()
        let url = try helper.fixture(duration: 1) { Float(0.04 * sin(2 * .pi * 100 * $0)) }
        defer { try? FileManager.default.removeItem(at: url) }
        var record = asset()
        record.duration = ProjectTime(seconds: 1)
        record.sourceEdit = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: record.duration))]
        var project = TrimatoProject()
        project.media = [record]
        _ = try project.append(asset: record)
        let player = ProjectPlayerViewModel()
        player.scopeKeyboardCommands(to: { false })
        defer { player.stopMixerPlayback(); player.cancelPreparation() }
        player.prepare(project: project, mediaURLs: [record.id: url])
        for _ in 0..<200 {
            if !player.isPreparing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(player.canControlPlayback)
        player.stageInsertionPlayhead(ProjectTime(seconds: 0.2), duration: project.duration)
        player.markIn()
        player.stageInsertionPlayhead(ProjectTime(seconds: 0.8), duration: project.duration)
        player.markOut()
        player.setPlaysCuttingBoardRange(true)
        let item = try #require(player.player.currentItem)
        #expect(player.playsCuttingBoardRange)
        #expect(!player.mixerLoopEnabled)
        #expect(abs(item.reversePlaybackEndTime.seconds - 0.2) < 0.001)
        #expect(abs(item.forwardPlaybackEndTime.seconds - 0.8) < 0.001)
        player.clearOut()
        #expect(!player.playsCuttingBoardRange)
        #expect(!item.forwardPlaybackEndTime.isValid)
        #expect(!item.reversePlaybackEndTime.isValid)
    }

    @Test func trackEffectsRenderOnceInPreviewAndExport() async throws {
        let helper = AudioEditorRevisionTests()
        let source = try helper.fixture(duration: 0.5) { Float(0.04 * sin(2 * .pi * 100 * $0)) }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("track-export-\(UUID()).wav")
        let previewOutput = FileManager.default.temporaryDirectory.appendingPathComponent("track-preview-\(UUID()).m4a")
        defer { for file in [source, output, previewOutput] { try? FileManager.default.removeItem(at: file) } }
        var record = asset()
        record.duration = ProjectTime(seconds: 0.5)
        record.sourceEdit = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: record.duration))]
        record.originalPath = source.path
        var project = TrimatoProject()
        project.media = [record]
        _ = try project.append(asset: record)
        let trackID = try #require(project.tracks.first?.id)
        let filter = eq(6)
        try project.setTrackEffects(trackID: trackID, filters: [filter], applying: [.tone])
        let beforeAppend = project
        _ = try project.append(asset: record)
        project.inheritTrackEffects(from: beforeAppend)
        let expected = try await ClipFilterRenderer.render(source: source, filters: [filter], audio: true, duration: 0.5)
        defer { try? FileManager.default.removeItem(at: expected) }
        let expectedSamples = try await helper.samples(expected)
        let expectedPower = helper.power(expectedSamples, start: 0.1, end: 0.4)
        let audition = try project.cuttingBoardPreview(trackID: trackID)
        let preview = try await ProjectCompositionBuilder.build(project: audition, mediaURLs: [record.id: source])
        defer { for file in preview.temporaryMediaURLs { try? FileManager.default.removeItem(at: file) } }
        let export = try #require(AVAssetExportSession(asset: preview.playbackAsset, presetName: AVAssetExportPresetAppleM4A))
        export.audioMix = preview.audioMix
        try await export.export(to: previewOutput, as: .m4a)
        try await ProjectExporter.export(project: project, mediaURLs: [record.id: source], format: .wav, to: output, progress: { _ in })
        for file in [previewOutput, output] {
            let samples = try await helper.samples(file)
            #expect(abs(Double(samples.count) / 48000 - 1) < 0.03)
            for start in [0.1, 0.6] {
                let power = helper.power(samples, start: start, end: start + 0.3)
                #expect(abs(10 * log10(power / expectedPower)) < 0.3)
            }
        }
    }

}
