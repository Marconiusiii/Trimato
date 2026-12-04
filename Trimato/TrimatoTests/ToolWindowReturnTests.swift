import Foundation
import Testing
@testable import Trimato

@MainActor
struct ToolWindowReturnTests {
    @Test(arguments: [false, true])
    func returningRestoresTheItemOrFallsBackToTheList(removeOrigin: Bool) throws {
        let duration = ProjectTime(seconds: 2)
        let asset = MediaAssetRecord(name: "Clip", originalPath: "/unused.wav", duration: duration,
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))])
        var project = TrimatoProject()
        project.media = [asset]
        let id = try project.append(asset: asset)
        let track = try #require(project.tracks.first { $0.clips.contains { $0.id == id } })
        let controller = ProjectController(document: ProjectDocument(project: project))
        let origin = ToolWindowReturn(controller: controller, target: .clip(id), trackID: track.id)

        if removeOrigin {
            project.tracks[try #require(project.tracks.firstIndex { $0.id == track.id })].clips.removeAll()
            controller.document.project = project
        }
        origin.restoreTimeline(in: controller)

        #expect(controller.activeTimelineTrackID == track.id)
        #expect(controller.timelineFocusRestoreTarget == (removeOrigin ? nil : .clip(id)))
        #expect(controller.timelineListFocusRestoreRequest == (removeOrigin ? 1 : 0))
    }

    @Test func laterWorkspaceNavigationTakesPrecedence() {
        let controller = ProjectController(document: ProjectDocument(project: TrimatoProject()))
        let origin = ToolWindowReturn(controller: controller, target: .clip(UUID()), trackID: nil)
        controller.beginWorkspaceNavigation(.editor)
        origin.restoreTimeline(in: controller)
        #expect(controller.timelineFocusRestoreRequest == 0)
        #expect(controller.timelineListFocusRestoreRequest == 0)
    }
}
