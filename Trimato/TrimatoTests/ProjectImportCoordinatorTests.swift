import Foundation
import Testing
@testable import Trimato

@Suite("Project import discovery")
struct ProjectImportCoordinatorTests {
	@Test func imageDiscoveryAndDecodeRecovery() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let drawing = root.appendingPathComponent("Drawing.svg")
		let other = root.appendingPathComponent("Other.tiff")
		try Data().write(to: other)
		try Data("invalid".utf8).write(to: drawing)
		#expect(try ProjectImportCoordinator.importableMediaURLs(in: root).map(\.lastPathComponent) == ["Drawing.svg", "Other.tiff"])
		for contents in ["invalid", #"<svg xmlns="http://www.w3.org/2000/svg" width="16385" height="1"/>"#,
			#"<svg xmlns="http://www.w3.org/2000/svg" width="11000" height="11000"/>"#] {
			try Data(contents.utf8).write(to: drawing)
			#expect(throws: MediaSourceError.self) { try StillImageRenderer.decode(drawing) }
		}
		try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40"><circle r="10"/></svg>"#.utf8).write(to: drawing)
		let imported = try await ProjectImportCoordinator.importAsset(at: drawing)
		#expect(imported.image != nil && imported.naturalWidth == 80 && imported.naturalHeight == 40)
	}

    @Test func recursivelyFindsSupportedMediaAndSkipsOtherFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrimatoImport-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent("Interview.mov"))
        try Data().write(to: nested.appendingPathComponent("Narration.wav"))
        try Data().write(to: nested.appendingPathComponent("Notes.txt"))

        let discovered = try ProjectImportCoordinator.importableMediaURLs(in: root)

        #expect(discovered.map(\.lastPathComponent) == ["Interview.mov", "Narration.wav"])
    }

    @Test func returnsOneSupportedFileOrNoUnsupportedFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrimatoImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("Walk.mkv")
        let text = root.appendingPathComponent("Notes.txt")
        try Data().write(to: movie)
        try Data().write(to: text)

        #expect(try ProjectImportCoordinator.importableMediaURLs(in: movie) == [movie])
        #expect(try ProjectImportCoordinator.importableMediaURLs(in: text).isEmpty)
    }
}
