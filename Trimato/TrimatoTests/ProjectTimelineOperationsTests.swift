import Foundation
import Testing
@testable import Trimato

struct ProjectTimelineOperationsTests {
    @Test func selectedClipsKeepTheirSpacingWithMagneticOff() throws {
        var project = TrimatoProject()
        let asset = fixtureAsset(name: "Picture", duration: 2)
        project.media = [asset]
        let track = project.createTrack(kind: .video, name: "Video 2")
        try project.setTrackMagnetic(id: track, enabled: false)
        let a = try project.append(asset: asset, toTrack: track)
        let b = try project.append(asset: asset, toTrack: track)
        let c = try project.append(asset: asset, toTrack: track)
        try project.moveTrackClip(id: c, to: .playhead, targetID: c, playhead: ProjectTime(seconds: 12))
        try project.moveTrackClip(id: a, to: .playhead, targetID: a, playhead: ProjectTime(seconds: 5))
        let originalB = project.timelineClip(id: b)
        try project.moveTrackClips(ids: [c, a], to: .playhead, targetID: c, playhead: ProjectTime(seconds: 20))
        #expect(project.timelineClip(id: a)?.timelineStart == ProjectTime(seconds: 20))
        #expect(project.timelineClip(id: c)?.timelineStart == ProjectTime(seconds: 27))
        try project.nudgeTrackClips(ids: [c, a], byFrames: -1)
        let frame = ProjectTime(seconds: 1 / 30.0)
        #expect(project.timelineClip(id: a)?.timelineStart == ProjectTime(seconds: 20) - frame)
        #expect(project.timelineClip(id: c)?.timelineStart == ProjectTime(seconds: 27) - frame)
        #expect(project.timelineClip(id: b) == originalB)
        let blocker = try project.append(asset: asset, toTrack: track)
        try project.moveTrackClip(id: blocker, to: .playhead, targetID: blocker, playhead: ProjectTime(seconds: 31))
        let baseline = project
        #expect(throws: ProjectTimelineError.self) {
            try project.moveTrackClips(ids: [a, c], to: .playhead, targetID: c, playhead: ProjectTime(seconds: 24))
        }
        #expect(project == baseline)
        #expect(throws: ProjectTimelineError.self) {
            try project.moveTrackClips(ids: [a, c], to: .playhead, targetID: a, playhead: ProjectTime(seconds: 2))
        }
        #expect(project == baseline)
    }

    @Test @MainActor func movingToPlayheadAndNudgingFromLaterSelectionUsesEarliestClip() throws {
        var project = TrimatoProject()
        let asset = fixtureAsset(name: "Take", duration: 2)
        project.media = [asset]
        let track = project.createTrack(kind: .video, name: "Video 2")
        try project.setTrackMagnetic(id: track, enabled: false)
        let ids = try (0..<3).map { _ in try project.append(asset: asset, toTrack: track) }
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.activeTimelineTrackID = track
        controller.toggleEditingClip(id: ids[2])
        controller.toggleEditingClip(id: ids[0])
        controller.timelinePlayhead = ProjectTime(seconds: 8)
        controller.moveClip(to: .playhead, targetID: ids[2])
        let placed = controller.project
        #expect(placed.timelineClip(id: ids[0])?.timelineStart == ProjectTime(seconds: 8))
        #expect(placed.timelineClip(id: ids[2])?.timelineStart == ProjectTime(seconds: 12))
        controller.beginClipMovement(id: ids[2])
        controller.moveFocusedTimelineClip(id: ids[2], by: 1)
        #expect(controller.project == placed)
        controller.finishClipMovement()
        let frame = ProjectTime(seconds: 1 / 30.0)
        #expect(controller.project.timelineClip(id: ids[0])?.timelineStart == ProjectTime(seconds: 8) + frame)
        #expect(controller.project.timelineClip(id: ids[2])?.timelineStart == ProjectTime(seconds: 12) + frame)
        #expect(controller.project.timelineClip(id: ids[1]) == project.timelineClip(id: ids[1]))
    }

    @Test @MainActor func liftedGroupSurvivesSwitchToAnEmptyCompatibleTrack() throws {
        var project = TrimatoProject()
        let asset = fixtureAsset(name: "Picture", duration: 2)
        project.media = [asset]
        let source = project.createTrack(kind: .video, name: "Source")
        let ids = try (0..<4).map { _ in try project.append(asset: asset, toTrack: source) }
        let destination = project.createTrack(kind: .video, name: "Video 2")
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.activeTimelineTrackID = source
        controller.toggleEditingClip(id: ids[0])
        controller.toggleEditingClip(id: ids[2])
        controller.beginClipMovement(id: ids[2])
        controller.activeTimelineTrackID = destination
        controller.selection = .project
        let target = try #require(controller.timelineMoveMenuTarget)
        #expect(controller.canMoveClip(to: .start, targetID: target))
        controller.moveClip(to: .start, targetID: target)
        #expect(controller.project.track(id: destination)?.sortedClips.map(\.id) == [ids[0], ids[2]])
        #expect(controller.selectedEditingClipIDs == [ids[0], ids[2]])
    }

    @Test func magneticGroupCarriesLinkedAudioWithEachVideoClip() throws {
        var project = TrimatoProject()
        let asset = fixtureAsset(name: "Take", duration: 2)
        project.media = [asset]
        let ids = try (0..<4).map { _ in try project.append(asset: asset) }
        try project.moveTrackClips(ids: [ids[2], ids[0]], to: .after, targetID: ids[3])
        for (index, id) in [ids[1], ids[3], ids[0], ids[2]].enumerated() {
            let video = try #require(project.timelineClip(id: id))
            let audioID = try #require(video.linkedClipID)
            #expect(video.timelineStart == ProjectTime(seconds: Double(index * 2)))
            #expect(project.timelineClip(id: audioID)?.timelineStart == video.timelineStart)
        }
    }

    @Test @MainActor func transitionDeleteCommandRequestsConfirmationBeforeChangingTheProject() {
        var project = TrimatoProject()
        let transition = TimelineTransition(trackID: UUID(), edge: .between,
            kind: .video(.crossDissolve), duration: ProjectTime(seconds: 1))
        project.transitions = [transition]
        let controller = ProjectController(document: ProjectDocument(project: project))
        controller.selection = .transition(transition.id)
        controller.deleteSelection()
        #expect(controller.transitionDeletionRequest == transition.id)
        #expect(controller.project == project)
        controller.transitionDeletionRequest = nil
        #expect(controller.project == project)
    }

    @Test func deletingASourceAssetRemovesItsTimelineUsesTransitionsAndFolderReference() throws {
        let removed = fixtureAsset(name: "Delete Me", duration: 12)
        let retained = fixtureAsset(name: "Keep Me", duration: 12)
        let folder = ProjectFolder(name: "Imports", assetIDs: [removed.id, retained.id])
        var project = TrimatoProject()
        project.media = [removed, retained]
        project.folders = [folder]
        let removedPrimaryID = try project.append(
            asset: removed,
            segments: [SourceSegment(sourceRange: ProjectTimeRange(
                start: ProjectTime(seconds: 1),
                duration: ProjectTime(seconds: 4)
            ))]
        )
        let retainedPrimaryID = try project.append(
            asset: retained,
            segments: [SourceSegment(sourceRange: ProjectTimeRange(
                start: ProjectTime(seconds: 1),
                duration: ProjectTime(seconds: 4)
            ))]
        )
        let additionalTrackID = project.createTrack(kind: .video, name: "Video 2")
        _ = try project.append(
            asset: removed,
            segments: [SourceSegment(sourceRange: ProjectTimeRange(
                start: ProjectTime(seconds: 6),
                duration: ProjectTime(seconds: 3)
            ))],
            toTrack: additionalTrackID
        )
        project.transitions = [TimelineTransition(
            trackID: try #require(project.tracks.first { $0.role == .primaryVideo }?.id),
            edge: .between,
            kind: .video(.crossDissolve),
            duration: ProjectTime(seconds: 1),
            leadingClipID: removedPrimaryID,
            trailingClipID: retainedPrimaryID
        )]

        #expect(project.sourceAssetTimelineUseCount(removed.id) == 3)

        project.removeSourceAsset(removed.id)

        #expect(project.asset(id: removed.id) == nil)
        #expect(project.asset(id: retained.id) != nil)
        #expect(project.folders.first?.assetIDs == [retained.id])
        #expect(project.primaryTimeline.allSatisfy { $0.assetID != removed.id })
        #expect(project.tracks.flatMap(\.clips).allSatisfy { $0.assetID != removed.id })
        #expect(project.cutaways.allSatisfy { $0.assetID != removed.id })
        #expect(project.transitions.isEmpty)
        #expect(project.timelineClip(id: retainedPrimaryID) != nil)
    }

    @Test func copyingAClipDuplicatesItAfterTheTargetWithoutCopyingTransitions() throws {
        let source = fixtureAsset(name: "Interview", duration: 12)
        var project = TrimatoProject()
        project.media = [source]
        let trackID = project.createTrack(kind: .video, name: "Main Video")
        let firstID = try project.append(
            asset: source,
            segments: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 3)))],
            toTrack: trackID
        )
        let secondID = try project.append(
            asset: source,
            segments: [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 3), duration: ProjectTime(seconds: 4)))],
            toTrack: trackID
        )

        let copiedID = try project.duplicateTrackClip(id: firstID, after: secondID)
        let clips = try #require(project.track(id: trackID)?.sortedClips)

        #expect(clips.map(\.id) == [firstID, secondID, copiedID])
        #expect(clips.map(\.timelineStart) == [.zero, ProjectTime(seconds: 3), ProjectTime(seconds: 7)])
        #expect(project.timelineClip(id: copiedID)?.linkedClipID == nil)
        #expect(project.transitions.isEmpty)
    }

    @Test func moveCopiedClipAfterTargetSupportsCompatibleTracksAndKeepsThemMagnetic() throws {
        var audio = fixtureAsset(name: "Music", duration: 20)
        audio.naturalWidth = nil
        audio.naturalHeight = nil
        var project = TrimatoProject()
        project.media = [audio]
        let sourceTrackID = project.createTrack(kind: .audio, name: "Music")
        let destinationTrackID = project.createTrack(kind: .audio, name: "Effects")
        try project.setTrackMagnetic(id: sourceTrackID, enabled: true)
        try project.setTrackMagnetic(id: destinationTrackID, enabled: true)
        let movingID = try project.append(asset: audio, segments: [
            SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2)))
        ], toTrack: sourceTrackID)
        let targetID = try project.append(asset: audio, segments: [
            SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 2), duration: ProjectTime(seconds: 3)))
        ], toTrack: destinationTrackID)

        try project.moveTrackClip(id: movingID, after: targetID)

        #expect(project.track(id: sourceTrackID)?.clips.isEmpty == true)
        #expect(project.track(id: destinationTrackID)?.sortedClips.map(\.id) == [targetID, movingID])
        #expect(project.timelineClip(id: movingID)?.timelineStart == ProjectTime(seconds: 3))
    }

    @Test func insertAtPlayheadSplitsAndPreservesBothSides() throws {
        let interview = fixtureAsset(name: "Interview", duration: 30)
        let cutaway = fixtureAsset(name: "Cutaway", duration: 5)
        var project = TrimatoProject()
        project.media = [interview, cutaway]
        _ = try project.append(asset: interview)

        _ = try project.insert(asset: cutaway, at: ProjectTime(seconds: 10))

        #expect(project.primaryTimeline.map(\.name) == ["Interview", "Cutaway", "Interview"])
        #expect(project.primaryTimeline.map(\.displayName) == ["Interview A", "Cutaway", "Interview B"])
        #expect(project.primaryTimeline.map(\.duration) == [
            ProjectTime(seconds: 10), ProjectTime(seconds: 5), ProjectTime(seconds: 20)
        ])
        #expect(project.duration == ProjectTime(seconds: 35))
    }

    @Test func bladeThenInsertFromTheSameSourceProducesAThenCThenB() throws {
        let source = fixtureAsset(name: "Clip01", duration: 30)
        let insertedRange = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 20),
            duration: ProjectTime(seconds: 3)
        ))]
        var project = TrimatoProject()
        project.media = [source]
        let originalID = try project.append(asset: source)

        _ = try project.splitClip(id: originalID, atTimelineTime: ProjectTime(seconds: 10))
        _ = try project.insert(
            asset: source,
            segments: insertedRange,
            at: ProjectTime(seconds: 10)
        )

        #expect(project.primaryTimeline.map(\.displayName) == ["Clip01 A", "Clip01 C", "Clip01 B"])
        #expect(project.primaryTimeline.map(\.duration) == [
            ProjectTime(seconds: 10),
            ProjectTime(seconds: 3),
            ProjectTime(seconds: 20),
        ])
    }

    @Test func insertingInsideAnUnsplitUseOfTheSameSourceProducesAThenCThenB() throws {
        let source = fixtureAsset(name: "Clip01", duration: 30)
        let insertedRange = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 24),
            duration: ProjectTime(seconds: 2)
        ))]
        var project = TrimatoProject()
        _ = try project.append(asset: source)

        _ = try project.insert(
            asset: source,
            segments: insertedRange,
            at: ProjectTime(seconds: 10)
        )

        #expect(project.primaryTimeline.map(\.displayName) == ["Clip01 A", "Clip01 C", "Clip01 B"])
    }

    @Test func movingLetteredClipsDoesNotRenameThem() throws {
        let source = fixtureAsset(name: "Clip-1", duration: 10)
        var project = TrimatoProject()
        let originalID = try project.append(asset: source)
        let rightID = try project.splitClip(
            id: originalID,
            atTimelineTime: ProjectTime(seconds: 4)
        )
        let namesBeforeMove = Dictionary(uniqueKeysWithValues: project.primaryTimeline.map { ($0.id, $0.displayName) })

        try project.moveClip(id: rightID, to: 0)

        #expect(project.primaryTimeline.map(\.displayName) == ["Clip-1 B", "Clip-1 A"])
        #expect(project.primaryTimeline.allSatisfy { namesBeforeMove[$0.id] == $0.displayName })
    }

    @Test func timelineLettersContinueAfterZ() throws {
        let source = fixtureAsset(name: "Clip01", duration: 1)
        var project = TrimatoProject()

        for _ in 0..<27 {
            _ = try project.append(asset: source)
        }

        #expect(project.primaryTimeline.first?.displayName == "Clip01 A")
        #expect(project.primaryTimeline[25].displayName == "Clip01 Z")
        #expect(project.primaryTimeline[26].displayName == "Clip01 AA")
    }

    @Test func distinctAssetsWithTheSameFilenameReceiveUniqueTimelineNames() throws {
        let first = fixtureAsset(name: "Interview.mov", duration: 2)
        let second = fixtureAsset(name: "Interview.mov", duration: 3)
        var project = TrimatoProject()

        _ = try project.append(asset: first)
        _ = try project.append(asset: second)

        #expect(first.id != second.id)
        #expect(project.primaryTimeline.map(\.displayName) == ["Interview.mov A", "Interview.mov B"])
    }

    @Test func cutawaysShareTheTimelineNameSequence() throws {
        let primary = fixtureAsset(name: "Interview", duration: 10)
        let first = fixtureAsset(name: "Angle", duration: 2)
        let second = fixtureAsset(name: "Angle", duration: 2)
        var project = TrimatoProject()
        _ = try project.append(asset: primary)

        _ = try project.addCutaway(asset: first, at: ProjectTime(seconds: 1), audioMode: .primaryAudio)
        _ = try project.addCutaway(asset: second, at: ProjectTime(seconds: 5), audioMode: .primaryAudio)

        #expect(project.cutaways.map(\.displayName) == ["Angle A", "Angle B"])
    }

    @Test func timelineRenamesAreTrimmedAndMustRemainUnique() throws {
        let first = fixtureAsset(name: "First", duration: 2)
        let second = fixtureAsset(name: "Second", duration: 3)
        var project = TrimatoProject()
        let firstID = try project.append(asset: first)
        let secondID = try project.append(asset: second)

        try project.renameTimelineClip(id: firstID, to: "  Opening  ")

        #expect(project.primaryTimeline.first?.displayName == "Opening")
        #expect(throws: ProjectTimelineError.duplicateName) {
            try project.renameTimelineClip(id: secondID, to: "opening")
        }
        #expect(throws: ProjectTimelineError.invalidName) {
            try project.renameTimelineClip(id: secondID, to: "   ")
        }
    }

    @Test func splittingARenamedClipCreatesUniqueLetteredNames() throws {
        let source = fixtureAsset(name: "Interview", duration: 10)
        var project = TrimatoProject()
        let clipID = try project.append(asset: source)
        try project.renameTimelineClip(id: clipID, to: "Opening")

        _ = try project.splitClip(id: clipID, atTimelineTime: ProjectTime(seconds: 4))

        #expect(project.primaryTimeline.map(\.displayName) == ["Opening A", "Opening B"])
    }

    @Test func replacingRemainderKeepsLeftAndLaterClips() throws {
        let interview = fixtureAsset(name: "Interview", duration: 30)
        let closing = fixtureAsset(name: "Closing", duration: 8)
        let replacement = fixtureAsset(name: "Replacement", duration: 5)
        var project = TrimatoProject()
        project.media = [interview, closing, replacement]
        _ = try project.append(asset: interview)
        _ = try project.append(asset: closing)

        _ = try project.replaceClipRemainder(with: replacement, at: ProjectTime(seconds: 10))

        #expect(project.primaryTimeline.map(\.name) == ["Interview", "Replacement", "Closing"])
        #expect(project.primaryTimeline.map(\.duration) == [
            ProjectTime(seconds: 10), ProjectTime(seconds: 5), ProjectTime(seconds: 8)
        ])
        #expect(project.duration == ProjectTime(seconds: 23))
    }

    @Test func automaticFormatResolvesFromTheFirstExistingTimelineClip() throws {
        var first = fixtureAsset(name: "Portrait", duration: 5)
        first.naturalWidth = 1_080
        first.naturalHeight = 1_920
        first.frameRate = 29.97
        let later = fixtureAsset(name: "Landscape", duration: 5)
        var project = TrimatoProject()
        project.media = [first, later]
        _ = try project.append(asset: first)
        _ = try project.append(asset: later)
        project.format = ProjectFormat(mode: .custom, width: 1_920, height: 1_080, frameRate: 60)

        project.applyProjectFormat(ProjectFormat(mode: .automatic))

        #expect(project.format.mode == .automatic)
        #expect(project.format.width == 1_080)
        #expect(project.format.height == 1_920)
        #expect(project.format.frameRate == 30_000.0 / 1_001.0)
    }

    @Test func automaticFormatNormalizesUnstableSourceFrameRates() throws {
        var source = fixtureAsset(name: "Variable frame rate", duration: 5)
        source.frameRate = 30.004427
        var project = TrimatoProject()
        project.media = [source]

        _ = try project.append(asset: source)

        #expect(project.format.frameRate == 30)
        #expect(ProjectFormat.stableFrameRate(29.971) == 30_000.0 / 1_001.0)
        #expect(ProjectFormat.stableFrameRate(48.1234) == 48.123)
    }

    @Test func automaticFormatRemainsUnresolvedWithoutATimelineClip() {
        var project = TrimatoProject()
        project.media = [fixtureAsset(name: "Imported Only", duration: 5)]

        project.applyProjectFormat(ProjectFormat(mode: .automatic))

        #expect(!project.format.isResolved)
    }

    @Test func customFormatValidationAcceptsFractionalRatesAndRejectsUnsafeValues() {
        #expect(ProjectFormatValidation.message(width: 1_920, height: 1_080, frameRate: 29.97) == nil)
        #expect(ProjectFormatValidation.message(width: 1_921, height: 1_080, frameRate: 30) != nil)
        #expect(ProjectFormatValidation.message(width: 1_920, height: 1_081, frameRate: 30) != nil)
        #expect(ProjectFormatValidation.message(width: 8_194, height: 1_080, frameRate: 30) != nil)
        #expect(ProjectFormatValidation.message(width: 1_920, height: 1_080, frameRate: 240.1) != nil)
    }

    @Test func projectResolutionChoicesRecognizePresetsAndPreserveUnconventionalFrames() {
        #expect(ProjectResolutionChoice.selection(width: 1_920, height: 1_080) == .fullHD)
        #expect(ProjectResolutionChoice.selection(width: 1_080, height: 1_920) == .verticalFullHD)
        #expect(ProjectResolutionChoice.selection(width: 1_080, height: 1_350) == .portraitFourByFive)
        #expect(ProjectResolutionChoice.selection(width: 1_234, height: 678) == .custom)
    }

    @Test func projectFrameRateChoicesRecognizeIntegerAndFractionalStandards() {
        #expect(ProjectFrameRateChoice.selection(frameRate: 30) == .fps30)
        #expect(ProjectFrameRateChoice.selection(frameRate: 23.976) == .fps23_976)
        #expect(ProjectFrameRateChoice.selection(frameRate: 30_000.0 / 1_001.0) == .fps29_97)
        #expect(ProjectFrameRateChoice.selection(frameRate: 48) == .custom)
    }

    @Test func aspectRatioLockAdjustsEitherDimensionAndKeepsEncoderSafeValues() {
        let widescreenRatio = 1_920.0 / 1_080.0

        #expect(ProjectAspectRatioLock.height(forWidth: 1_280, ratio: widescreenRatio) == 720)
        #expect(ProjectAspectRatioLock.width(forHeight: 720, ratio: widescreenRatio) == 1_280)
        #expect(ProjectAspectRatioLock.height(forWidth: 1_001, ratio: widescreenRatio)?.isMultiple(of: 2) == true)
        #expect(ProjectAspectRatioLock.height(forWidth: 1_920, ratio: 0) == nil)
    }

    @Test func unlockedCustomDimensionsChangeIndependently() {
        let widthEdit = ProjectAspectRatioLock.dimensions(
            afterEditingWidth: 1_234,
            currentHeight: 1_080,
            ratio: 1_920.0 / 1_080.0,
            isLocked: false
        )
        let heightEdit = ProjectAspectRatioLock.dimensions(
            afterEditingHeight: 678,
            currentWidth: widthEdit.width,
            ratio: 1_920.0 / 1_080.0,
            isLocked: false
        )

        #expect(widthEdit.width == 1_234)
        #expect(widthEdit.height == 1_080)
        #expect(heightEdit.width == 1_234)
        #expect(heightEdit.height == 678)
    }

    @Test func projectMediaConformanceExplainsPillarboxingAndFrameRateConversion() {
        var portrait = fixtureAsset(name: "Phone", duration: 5)
        portrait.naturalWidth = 1_080
        portrait.naturalHeight = 1_920
        portrait.frameRate = 60
        let description = ProjectMediaConformance.describe(
            asset: portrait,
            projectFormat: ProjectFormat(mode: .custom, width: 1_920, height: 1_080, frameRate: 30)
        )

        #expect(description.fit?.contains("pillarboxed on the left and right") == true)
        #expect(description.fit?.contains("without stretching or cropping") == true)
        #expect(description.frameRate?.contains("60 fps source rendered at the 30 fps project rate") == true)
        #expect(description.frameRate?.contains("Clip speed and audio duration remain unchanged") == true)
    }

    @Test func projectMediaConformanceExplainsLetterboxing() {
        var wide = fixtureAsset(name: "Wide", duration: 5)
        wide.naturalWidth = 2_560
        wide.naturalHeight = 1_080
        let description = ProjectMediaConformance.describe(
            asset: wide,
            projectFormat: ProjectFormat(mode: .custom, width: 1_920, height: 1_080, frameRate: 30)
        )

        #expect(description.fit?.contains("letterboxed above and below") == true)
    }

    @Test func cutawaysDoNotChangePrimaryDuration() throws {
        let interview = fixtureAsset(name: "Interview", duration: 30)
        let cutaway = fixtureAsset(name: "Cutaway", duration: 5)
        var project = TrimatoProject()
        project.media = [interview, cutaway]
        _ = try project.append(asset: interview)

        let id = try project.addCutaway(
            asset: cutaway,
            at: ProjectTime(seconds: 10),
            audioMode: .sourceAudio
        )

        #expect(project.duration == ProjectTime(seconds: 30))
        #expect(project.cutaways.first?.id == id)
        #expect(project.cutaways.first?.end == ProjectTime(seconds: 15))
    }

    @Test func overlappingAndOverhangingCutawaysAreRejected() throws {
        let interview = fixtureAsset(name: "Interview", duration: 30)
        let cutaway = fixtureAsset(name: "Cutaway", duration: 5)
        var project = TrimatoProject()
        project.media = [interview, cutaway]
        _ = try project.append(asset: interview)
        _ = try project.addCutaway(asset: cutaway, at: ProjectTime(seconds: 10), audioMode: .primaryAudio)

        #expect(throws: ProjectTimelineError.cutawayOverlap) {
            try project.addCutaway(asset: cutaway, at: ProjectTime(seconds: 12), audioMode: .sourceAudio)
        }
        #expect(throws: ProjectTimelineError.cutawayDoesNotFit) {
            try project.addCutaway(asset: cutaway, at: ProjectTime(seconds: 28), audioMode: .sourceAudio)
        }
    }

    @Test func movingAClipKeepsItsIdentity() throws {
        let first = fixtureAsset(name: "First", duration: 2)
        let second = fixtureAsset(name: "Second", duration: 3)
        var project = TrimatoProject()
        let firstID = try project.append(asset: first)
        _ = try project.append(asset: second)

        try project.moveClip(id: firstID, to: 1)

        #expect(project.primaryTimeline.map(\.name) == ["Second", "First"])
        #expect(project.primaryTimeline.last?.id == firstID)
    }

    @Test @MainActor func playheadResolutionFollowsMagneticClipReordering() throws {
        let first = fixtureAsset(name: "First", duration: 2)
        let second = fixtureAsset(name: "Second", duration: 3)
        var project = TrimatoProject()
        let firstID = try project.append(asset: first)
        let secondID = try project.append(asset: second)
        try project.moveClip(id: secondID, to: 0)
        let controller = ProjectController(document: ProjectDocument(project: project))

        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 1))?.id == secondID)
        #expect(controller.primaryTimelineClip(at: ProjectTime(seconds: 4))?.id == firstID)
    }

    @Test func updatingOneUseOfASourceLeavesItsOtherTimelineEntryUnchanged() throws {
        let source = fixtureAsset(name: "Interview", duration: 10)
        var project = TrimatoProject()
        project.media = [source]
        let firstID = try project.append(asset: source)
        let secondID = try project.append(asset: source)
        let replacement = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1),
            duration: ProjectTime(seconds: 3)
        ))]

        try project.updateTimelineClip(id: firstID, segments: replacement)

        #expect(project.primaryTimeline.first(where: { $0.id == firstID })?.segments == replacement)
        #expect(project.primaryTimeline.first(where: { $0.id == secondID })?.duration == ProjectTime(seconds: 10))
    }

    @Test func updatingAClipChangesDurationAndMagneticallyMovesTheFollowingClip() throws {
        let first = fixtureAsset(name: "Interview", duration: 10)
        let second = fixtureAsset(name: "Closing", duration: 5)
        var project = TrimatoProject()
        project.media = [first, second]
        let firstID = try project.append(asset: first)
        let secondID = try project.append(asset: second)

        try project.updateTimelineClip(id: firstID, segments: [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1),
            duration: ProjectTime(seconds: 3)
        ))])

        #expect(project.startTime(of: secondID) == ProjectTime(seconds: 3))
        #expect(project.duration == ProjectTime(seconds: 8))
    }

    @Test func shorteningTheStorylineCannotLeaveACutawayBeyondItsEnd() throws {
        let primary = fixtureAsset(name: "Interview", duration: 10)
        let cutaway = fixtureAsset(name: "Cutaway", duration: 3)
        var project = TrimatoProject()
        project.media = [primary, cutaway]
        let primaryID = try project.append(asset: primary)
        _ = try project.addCutaway(
            asset: cutaway,
            at: ProjectTime(seconds: 7),
            audioMode: .sourceAudio
        )

        #expect(throws: ProjectTimelineError.cutawayDoesNotFit) {
            try project.updateTimelineClip(id: primaryID, segments: [SourceSegment(sourceRange: ProjectTimeRange(
                start: .zero,
                duration: ProjectTime(seconds: 8)
            ))])
        }
    }

    @Test func automaticFormatWaitsForTheFirstVideoAfterAudio() throws {
        var audio = fixtureAsset(name: "Narration", duration: 2)
        audio.naturalWidth = nil
        audio.naturalHeight = nil
        audio.frameRate = nil
        let video = fixtureAsset(name: "Picture", duration: 3)
        var project = TrimatoProject()
        project.media = [audio, video]

        _ = try project.append(asset: audio)
        #expect(!project.format.isResolved)
        _ = try project.append(asset: video)

        #expect(project.format.width == video.naturalWidth)
        #expect(project.format.height == video.naturalHeight)
        #expect(project.format.frameRate == video.frameRate)
    }

    @Test func audioOnlyMediaCannotBecomeAVisualCutaway() throws {
        let primary = fixtureAsset(name: "Picture", duration: 5)
        var audio = fixtureAsset(name: "Music", duration: 2)
        audio.naturalWidth = nil
        audio.naturalHeight = nil
        audio.frameRate = nil
        var project = TrimatoProject()
        project.media = [primary, audio]
        _ = try project.append(asset: primary)

        #expect(throws: ProjectTimelineError.audioOnlyCutaway) {
            try project.addCutaway(asset: audio, at: .zero, audioMode: .sourceAudio)
        }
    }
}
