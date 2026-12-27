import Foundation
import Testing
@testable import Trimato

@Suite("Media relinking")
@MainActor
struct MediaRelinkingTests {
    private func asset(_ path: String = "/old/Interview.mov", seconds: Double = 30) -> MediaAssetRecord {
        MediaAssetRecord(name: "Interview with Maya", originalPath: path,
            duration: ProjectTime(seconds: seconds), naturalWidth: 1920, naturalHeight: 1080,
            frameRate: 30, hasAudio: true,
            sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 2), duration: ProjectTime(seconds: 8)))])
    }

    @Test func folderMatchUsesOriginalFilenameAndFolderSuffix() throws {
        let expected = URL(fileURLWithPath: "/new/Day 1/Interview.mov")
        let other = URL(fileURLWithPath: "/new/Day 2/Interview.mov")
        #expect(try MediaRelinking.match(originalPath: "/old/Day 1/Interview.mov", files: [other, expected]) == expected)
        #expect(throws: (any Error).self) {
            try MediaRelinking.match(originalPath: "/old/Interview.mov", files: [other, expected])
        }
        #expect(throws: (any Error).self) {
            try MediaRelinking.match(originalPath: "/old/Missing.mov", files: [expected])
        }
    }

    @Test func oneFileCannotSilentlyReplaceDifferentOriginals() throws {
        let first = asset("/old/Day 1/Interview.mov")
        let second = asset("/old/Day 2/Interview.mov")
        let candidate = URL(fileURLWithPath: "/new/Interview.mov")
        #expect(throws: (any Error).self) {
            try MediaRelinking.uniqueMatch(for: first, among: [first, second], files: [candidate])
        }
        let sameOriginal = asset(first.originalPath)
        #expect(try MediaRelinking.uniqueMatch(for: first, among: [first, sameOriginal], files: [candidate]) == candidate)
    }

    @Test func shortFileErrorNamesBothFilesAndRecovery() throws {
        do {
            _ = try MediaRelinking.replacement(asset("/new/Trailer.mov", seconds: 5), for: asset(), requiredEnd: ProjectTime(seconds: 10))
            Issue.record("Short media was accepted")
        } catch {
            #expect(error.localizedDescription.contains("\"Trailer.mov\" cannot relink \"Interview.mov\""))
            #expect(error.localizedDescription.contains("too short"))
            #expect(error.localizedDescription.contains("Choose the original"))
        }
    }

    @Test func missingAudioAndVideoHaveDistinctReasons() throws {
        var candidate = asset("/new/Interview.mov")
        candidate.hasAudio = false
        do {
            _ = try MediaRelinking.replacement(candidate, for: asset(), requiredEnd: .zero)
            Issue.record("Missing audio was accepted")
        } catch { #expect(error.localizedDescription.contains("has no audio")) }
        candidate.hasAudio = true
        candidate.naturalWidth = nil
        candidate.naturalHeight = nil
        do {
            _ = try MediaRelinking.replacement(candidate, for: asset(), requiredEnd: .zero)
            Issue.record("Missing video was accepted")
        } catch { #expect(error.localizedDescription.contains("has no video")) }
    }

    @Test func replacementPreservesSourceEditsAndIdentity() throws {
        let original = asset()
        let replacement = try MediaRelinking.replacement(asset("/new/Interview.mov"), for: original,
                                                          requiredEnd: ProjectTime(seconds: 10))
        #expect(replacement.id == original.id)
        #expect(replacement.name == original.name)
        #expect(replacement.sourceEdit == original.sourceEdit)
        #expect(replacement.originalPath == "/new/Interview.mov")
    }

    @Test func imageRelinkPreservesAppearanceAndRejectsVideo() throws {
        var original = asset("/old/Title.png")
        original.image = ImageAppearance(opacity: 65, scale: 80)
        var candidate = asset("/new/Title.png", seconds: 5)
        candidate.image = ImageAppearance()
        let result = try MediaRelinking.replacement(candidate, for: original, requiredEnd: ProjectTime(seconds: 30))
        #expect(result.image == original.image)
        #expect(result.duration == original.duration)
        #expect(result.sourceEdit == original.sourceEdit)
        #expect(throws: (any Error).self) {
            try MediaRelinking.replacement(asset(), for: original, requiredEnd: .zero)
        }
        #expect(throws: (any Error).self) {
            try MediaRelinking.replacement(candidate, for: asset(), requiredEnd: .zero)
        }
    }

    @Test func batchRelinkLeavesUnresolvedSourcesAndTimelineIntactAndUndoesTogether() throws {
        let first = asset()
        let second = asset("/old/Birds.mov")
        let missing = asset("/old/River.mov")
        var project = TrimatoProject()
        project.media = [first, second, missing]
        _ = try project.append(asset: first)
        _ = try project.append(asset: second)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.installUndoManager(undo)
        let replacements = try [first, second].map {
            try MediaRelinking.replacement(asset("/new/" + URL(fileURLWithPath: $0.originalPath).lastPathComponent),
                                           for: $0, requiredEnd: ProjectTime(seconds: 10))
        }
        undo.beginUndoGrouping()
        controller.applyRelinkReplacements(replacements)
        undo.endUndoGrouping()
        #expect(controller.project.media[2] == missing)
        #expect(controller.project.tracks == project.tracks)
        #expect(controller.project.media[0].originalPath == "/new/Interview.mov")
        #expect(controller.project.media[1].originalPath == "/new/Birds.mov")
        undo.undo()
        #expect(controller.project == project)
        undo.redo()
        #expect(controller.project.media[0] == replacements[0])
        #expect(controller.project.media[1] == replacements[1])
    }

    @Test func folderScanIncludesNestedFilesAndIgnoresSymbolicLinks() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("Day 1")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let file = child.appendingPathComponent("Interview.mov")
        try Data("Interview fixture".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Alias.mov"), withDestinationURL: file)
		let files = try await MediaRelinking.files(in: folder)
		#expect(files.map { $0.resolvingSymlinksInPath() } == [file.resolvingSymlinksInPath()])
		#expect(files.map(\.lastPathComponent) == ["Interview.mov"])
    }
}
