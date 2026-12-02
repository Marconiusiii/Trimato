import AppKit
import Foundation
import Testing
@testable import Trimato

@Suite("Project source hierarchy")
struct ProjectSourceItemTests {
    @Test func controlReturnAndControlKeypadEnterMatchTheNativeContextMenuShortcut() {
        #expect(NativeContextMenuShortcut.matches(keyCode: 36, modifiers: .control))
        #expect(NativeContextMenuShortcut.matches(keyCode: 76, modifiers: .control))
        #expect(!NativeContextMenuShortcut.matches(keyCode: 36, modifiers: []))
        #expect(!NativeContextMenuShortcut.matches(keyCode: 36, modifiers: [.control, .shift]))
    }

    @Test func timelineAndClipsFolderAppearUnderTheProjectRoot() {
        let first = makeAsset(name: "Interview")
        let second = makeAsset(name: "Cutaway")
        var project = TrimatoProject(name: "Documentary")
        project.media = [first, second]

        let root = ProjectSourceItem.hierarchy(for: project)

        #expect(root.id == .project(project.id))
        #expect(root.children.map(\.id) == [
            .timeline(project.id),
            .clips(project.id),
        ])
        #expect(root.children[1].children.map(\.id) == [.asset(first.id), .asset(second.id)])
    }

    @Test func folderedClipsAppearOnceInsideTheirFolder() {
        let unfiled = makeAsset(name: "Interview")
        let filed = makeAsset(name: "B-roll")
        let folder = ProjectFolder(name: "Exterior", assetIDs: [filed.id])
        var project = TrimatoProject(name: "Documentary")
        project.media = [unfiled, filed]
        project.folders = [folder]

        let root = ProjectSourceItem.hierarchy(for: project)

        #expect(root.children.map(\.id) == [
            .timeline(project.id),
            .clips(project.id),
            .folder(folder.id),
        ])
        #expect(root.children[1].children.map(\.id) == [.asset(unfiled.id)])
        #expect(root.children.last?.children.map(\.id) == [.asset(filed.id)])
    }

    @Test func pastedSourceFocusChoosesTheFirstNewAssetInImportOrder() throws {
        let existing = makeAsset(name: "Existing")
        let firstPasted = makeAsset(name: "First Pasted")
        let secondPasted = makeAsset(name: "Second Pasted")

        let focusedID = ProjectSourcePasteFocus.firstImportedAssetID(
            existingAssetIDs: [existing.id],
            assets: [existing, firstPasted, secondPasted]
        )

        #expect(focusedID == firstPasted.id)
    }

    @Test func pastedSourceFocusHasNoTargetWhenImportAddsNothing() {
        let existing = makeAsset(name: "Existing")

        let focusedID = ProjectSourcePasteFocus.firstImportedAssetID(
            existingAssetIDs: [existing.id],
            assets: [existing]
        )

        #expect(focusedID == nil)
    }

    @Test @MainActor func pasteFocusReturnsOnceAfterImportCompletion() {
        let document = ProjectDocument()
        let controller = ProjectController(document: document)
        let prior = makeAsset(name: "Existing")
        let imported = makeAsset(name: "Imported")
        document.project.media = [prior]
        controller.beginProjectSourceImportFocus(returningTo: .asset(prior.id))
        controller.isImporting = true
        document.project.media.append(imported)
        #expect(!controller.finishProjectSourceImportFocus())
        #expect(controller.projectSourceFocusRequest.revision == 0)
        controller.isImporting = false
        let progress = OperationProgressWindowSession(
            operation: OperationProgress(title: "Importing Files"), postsAnnouncements: false)
        progress.finish(outcome: .completed) { _ = controller.finishProjectSourceImportFocus() }
        #expect(controller.projectSourceFocusRequest.revision == 0)
        progress.completeDismissal()
        #expect(controller.projectSourceFocusRequest.target == .asset(imported.id))
        let revision = controller.projectSourceFocusRequest.revision
        #expect(!controller.finishProjectSourceImportFocus())
        #expect(controller.projectSourceFocusRequest.revision == revision)
    }

    @Test @MainActor func cancelledOrDuplicatePasteReturnsToItsOrigin() {
        let document = ProjectDocument()
        let controller = ProjectController(document: document)
        let prior = makeAsset(name: "Existing")
        document.project.media = [prior]
        controller.beginProjectSourceImportFocus(returningTo: .asset(prior.id))
        #expect(controller.finishProjectSourceImportFocus())
        #expect(controller.projectSourceFocusRequest.target == .asset(prior.id))
        #expect(!controller.finishProjectSourceImportFocus())
    }

    @Test func sourceDeletionConfirmationIsNamedAndExplainsTimelineRemoval() {
        #expect(ProjectSourceDeletionConfirmation.title == "Delete Media?")
        #expect(ProjectSourceDeletionConfirmation.message(
            clipName: "Interview",
            timelineUseCount: 0
        ) == "Remove Interview from the project? The file stays in Finder. This can be undone.")
        #expect(ProjectSourceDeletionConfirmation.message(
            clipName: "Interview",
            timelineUseCount: 2
        ) == "Interview is used by 2 timeline clips. Deleting it from the project will also remove those timeline clips and their transitions. The file stays in Finder. This can be undone.")
    }

	@Test func sourceFocusFallsBackToClipsWhenTheLastGeneratorDisappears() {
		var definition = GeneratorDefinition()
		definition.kind = .silence
		let silence = definition.assetRecord()
		var project = TrimatoProject()
		project.media = [makeAsset(name: "Interview"), silence]
		let selectedSilence = ProjectSourceFocusRequest(target: .asset(silence.id), revision: 1)
		let selectedGenerators = ProjectSourceFocusRequest(target: .generators(project.id), revision: 2)
		let before = ProjectSourceItem.hierarchy(for: project)
		#expect(selectedSilence.destination(in: before, projectID: project.id) == .asset(silence.id))
		#expect(selectedGenerators.destination(in: before, projectID: project.id) == .generators(project.id))

		project.media.removeAll { $0.id == silence.id }
		let after = ProjectSourceItem.hierarchy(for: project)
		let fallback = ProjectSourceItemID.clips(project.id)
		#expect(selectedSilence.destination(in: after, projectID: project.id) == fallback)
		#expect(selectedGenerators.destination(in: after, projectID: project.id) == fallback)
		#expect(after.item(withID: fallback) != nil)
	}

	@Test func deletingLinkedSilenceExplainsTheFreezeFrameRemoval() {
		let message = ProjectSourceDeletionConfirmation.message(
			clipName: "Silence", timelineUseCount: 1, linkedFreezeFrameCount: 1)
		#expect(message.contains("the linked Freeze Frame"))
	}

    @Test func sourceDeletionFocusChoosesNextThenPreviousThenClips() {
        let first = makeAsset(name: "First")
        let second = makeAsset(name: "Second")
        let third = makeAsset(name: "Third")
        let projectID = UUID()

        #expect(ProjectSourceDeletionFocus.target(
            afterDeleting: second.id,
            from: [first, second, third],
            projectID: projectID
        ) == .asset(third.id))
        #expect(ProjectSourceDeletionFocus.target(
            afterDeleting: third.id,
            from: [first, second, third],
            projectID: projectID
        ) == .asset(second.id))
        #expect(ProjectSourceDeletionFocus.target(
            afterDeleting: first.id,
            from: [first],
            projectID: projectID
        ) == .clips(projectID))
    }

    @Test func generatorsAppearOnlyInTheirOwnFolderIncludingOlderFolderAssignments() {
        let imported = makeAsset(name: "Interview")
        let generated = GeneratorDefinition().assetRecord()
        var project = TrimatoProject()
        project.media = [imported, generated]
        let folder = ProjectFolder(name: "User Folder", assetIDs: [imported.id, generated.id])
        project.folders = [folder]
        let root = ProjectSourceItem.hierarchy(for: project)
        #expect(root.item(withID: .clips(project.id))?.children.isEmpty == true)
        #expect(root.item(withID: .folder(folder.id))?.children.map(\.id) == [.asset(imported.id)])
        #expect(root.item(withID: .generators(project.id))?.children.map(\.id) == [.asset(generated.id)])
        #expect(ProjectSourceItem.importedAssets(in: project) == [imported])
    }

    @Test func addingTransitionsDoesNotAddSourceRowsOrMediaRecords() throws {
        var project = TrimatoProject()
        let asset = makeAsset(name: "Imported")
        project.media = [asset]
        let trackID = project.createTrack(kind: .audio)
        let clipID = try project.append(asset: asset, segments: nil, toTrack: trackID)
        let before = ProjectSourceItem.hierarchy(for: project)
        try project.addTransition(TimelineTransition(trackID: trackID, edge: .intro, kind: .audio(.fade),
                                                     duration: ProjectTime(seconds: 1), leadingClipID: nil,
                                                     trailingClipID: clipID))
        #expect(ProjectSourceItem.hierarchy(for: project) == before)
        #expect(project.media == [asset])
    }

    @Test func deletionFocusDoesNotJumpBetweenImportedAndGeneratedClips() {
        let imported = makeAsset(name: "Interview")
        let first = GeneratorDefinition().assetRecord()
        let second = GeneratorDefinition().assetRecord()
        var project = TrimatoProject()
        project.media = [first, imported, second]
        #expect(ProjectSourceItem.deletionFocus(afterDeleting: first.id, in: project) == .asset(second.id))
        #expect(ProjectSourceItem.deletionFocus(afterDeleting: imported.id, in: project) == .clips(project.id))
    }

    @Test func nativeOutlineExpansionFindsTheExactAncestorsForEveryAssetKind() {
        let unfiled = makeAsset(name: "Interview")
        let filed = makeAsset(name: "B-roll")
        let generated = GeneratorDefinition().assetRecord()
        let folder = ProjectFolder(name: "Exterior", assetIDs: [filed.id])
        var project = TrimatoProject(name: "Documentary")
        project.media = [unfiled, filed, generated]
        project.folders = [folder]

        let root = ProjectSourceItem.hierarchy(for: project)

        #expect(root.ancestorIDs(of: .asset(unfiled.id)) == [
            .project(project.id), .clips(project.id),
        ])
        #expect(root.ancestorIDs(of: .asset(filed.id)) == [
            .project(project.id), .folder(folder.id),
        ])
        #expect(root.ancestorIDs(of: .asset(generated.id)) == [
            .project(project.id), .generators(project.id),
        ])
        #expect(root.ancestorIDs(of: .project(project.id)).isEmpty)
        #expect(root.ancestorIDs(of: .asset(UUID())).isEmpty)
    }

    @Test func nativeOutlineDefaultsEverySourceContainerToExpanded() {
        let filed = makeAsset(name: "B-roll")
        let generated = GeneratorDefinition().assetRecord()
        let folder = ProjectFolder(name: "Exterior", assetIDs: [filed.id])
        var project = TrimatoProject(name: "Documentary")
        project.media = [filed, generated]
        project.folders = [folder]

        let root = ProjectSourceItem.hierarchy(for: project)

        #expect(root.defaultExpandedIDs == [
            .project(project.id),
            .clips(project.id),
            .folder(folder.id),
            .generators(project.id),
        ])
    }

    private func makeAsset(name: String) -> MediaAssetRecord {
        MediaAssetRecord(
            name: name,
            originalPath: "/tmp/\(name).mov",
            duration: ProjectTime(seconds: 5),
            hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(
                start: .zero,
                duration: ProjectTime(seconds: 5)
            ))]
        )
    }
}
