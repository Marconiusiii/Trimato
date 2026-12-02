import Foundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

final class ProjectDocument: ReferenceFileDocument {
    typealias Snapshot = TrimatoProject

    static var readableContentTypes: [UTType] { [.trimatoProject] }
    static var writableContentTypes: [UTType] { [.trimatoProject] }

    let objectWillChange = ObservableObjectPublisher()
    private var storedProject: TrimatoProject
    var project: TrimatoProject {
        get { storedProject }
        set {
            hasPendingMixNotification = false
            objectWillChange.send()
            storedProject = newValue
            setHasUnsavedChanges(newValue != explicitlySavedProject)
        }
    }
    private var hasPendingMixNotification = false

    /// Keep saves and dirty-state checks current without invalidating every
    /// workspace view for each step of a live audio adjustment.
    func updateLiveMix(_ project: TrimatoProject) {
        storedProject = project
        hasPendingMixNotification = true
        setHasUnsavedChanges(project != explicitlySavedProject)
    }

    func flushLiveMixNotification() {
        guard hasPendingMixNotification else { return }
        hasPendingMixNotification = false
        objectWillChange.send()
    }

    private(set) var hasUnsavedChanges = false
    let unsavedChangesDidChange: CurrentValueSubject<Bool, Never>

    private var explicitlySavedProject: TrimatoProject

    init(project: TrimatoProject = TrimatoProject(), isExplicitlySaved: Bool = true) {
        storedProject = project
        explicitlySavedProject = isExplicitlySaved ? project : TrimatoProject()
        hasUnsavedChanges = !isExplicitlySaved
        unsavedChangesDidChange = CurrentValueSubject(!isExplicitlySaved)
    }

    convenience init(clip request: ExternalMediaOpenRequest) {
        var project = TrimatoProject(name: request.originalURL.deletingPathExtension().lastPathComponent)
        project.id = request.id
        project.cuttingBoard = CuttingBoardFile(source: MediaFileReference(originalPath: request.originalURL.path,
            bookmarkData: request.bookmarkData))
        self.init(project: project)
    }

    required init(configuration: ReadConfiguration) throws {
        let decoded = try Self.decodeProject(from: configuration.file)
        storedProject = decoded
        explicitlySavedProject = decoded
        unsavedChangesDidChange = CurrentValueSubject(false)
    }

    static func decodeProject(from wrapper: FileWrapper) throws -> TrimatoProject {
        let data: Data
        if wrapper.isDirectory {
            guard let manifest = wrapper.fileWrappers?["project.json"],
                  manifest.isRegularFile,
                  let manifestData = manifest.regularFileContents else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = manifestData
        } else if wrapper.isRegularFile, let regularData = wrapper.regularFileContents {
            data = regularData
        } else {
            throw CocoaError(.fileReadCorruptFile)
        }

        if let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = manifest["schemaVersion"] as? Int,
           version > TrimatoProject.currentSchemaVersion {
            throw CocoaError(.fileReadCorruptFile)
        }
		var project = try JSONDecoder().decode(TrimatoProject.self, from: data)
		if wrapper.isDirectory, let directory = wrapper.fileWrappers?["Freeze Frames"], directory.isDirectory,
		   let frames = directory.fileWrappers {
			for index in project.media.indices where project.media[index].image != nil {
				let name = "\(project.media[index].id.uuidString).png"
				if let frame = frames[name], frame.isRegularFile {
					project.media[index].embeddedFreezeFramePNG = frame.regularFileContents
				}
			}
		}
		project.removeOrphanedFreezeFrameSilence()
		return project
    }

    func snapshot(contentType: UTType) throws -> TrimatoProject {
        project
    }

    func fileWrapper(snapshot: TrimatoProject, configuration: WriteConfiguration) throws -> FileWrapper {
        try Self.packageWrapper(for: snapshot)
    }

    static func packageWrapper(for project: TrimatoProject) throws -> FileWrapper {
		var manifest = project
		var frames: [String: FileWrapper] = [:]
		for index in manifest.media.indices {
			guard let png = manifest.media[index].embeddedFreezeFramePNG else { continue }
			frames["\(manifest.media[index].id.uuidString).png"] = FileWrapper(regularFileWithContents: png)
			manifest.media[index].embeddedFreezeFramePNG = nil
		}
		let data = try Self.manifestData(for: manifest)
		var files = ["project.json": FileWrapper(regularFileWithContents: data)]
		if !frames.isEmpty {
			files["Freeze Frames"] = FileWrapper(directoryWithFileWrappers: frames)
		}
		return FileWrapper(directoryWithFileWrappers: files)
    }

    static func writeNewProject(
        _ project: TrimatoProject,
        toFolderAt folderURL: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard !fileManager.fileExists(atPath: folderURL.path) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: folderURL.path])
        }
        let folderName = folderURL.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folderName.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }

        var savedProject = project
        savedProject.name = folderName
        let packageURL = folderURL
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathExtension(UTType.trimatoProject.preferredFilenameExtension ?? "trimato")
        let package = try packageWrapper(for: savedProject)
        let folder = FileWrapper(directoryWithFileWrappers: [
            packageURL.lastPathComponent: package,
            "Recordings": FileWrapper(directoryWithFileWrappers: [:])
        ])
        let staging = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: folderURL, create: true)
        defer { try? fileManager.removeItem(at: staging) }
        let prepared = staging.appendingPathComponent(folderName, isDirectory: true)
        try folder.write(to: prepared, options: .atomic, originalContentsURL: nil)
        try Task.checkCancellation()
        // A competing creation must fail, never replace a folder that appeared while preparing.
        try fileManager.moveItem(at: prepared, to: folderURL)
        return packageURL
    }

    static func manifestData(for project: TrimatoProject) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(project)
    }

    func markCurrentProjectAsExplicitlySaved() {
        markProjectAsExplicitlySaved(project)
    }

    func markProjectAsExplicitlySaved(_ savedProject: TrimatoProject) {
        explicitlySavedProject = savedProject
        setHasUnsavedChanges(project != savedProject)
    }

    @discardableResult
    func restoreExplicitlySavedProject() -> TrimatoProject {
        let discardedProject = project
        project = explicitlySavedProject
        setHasUnsavedChanges(false)
        return discardedProject
    }

    func reinstateDiscardedProject(_ discardedProject: TrimatoProject) {
        project = discardedProject
    }

    func updatePlaybackPreparation(
        assetID: UUID,
        playbackMode: ProjectMediaPlaybackMode?,
        proxyCacheKey: UUID?,
        sourceFingerprint: SourceMediaFingerprint?
    ) {
        func update(_ project: inout TrimatoProject) {
            guard let index = project.media.firstIndex(where: { $0.id == assetID }) else { return }
            project.media[index].playbackMode = playbackMode
            project.media[index].proxyCacheKey = proxyCacheKey
            project.media[index].sourceFingerprint = sourceFingerprint
        }

        var liveProject = storedProject
        var savedProject = explicitlySavedProject
        update(&liveProject)
        update(&savedProject)
        explicitlySavedProject = savedProject
        storedProject = liveProject
        setHasUnsavedChanges(liveProject != savedProject)
    }

    private func setHasUnsavedChanges(_ newValue: Bool) {
        guard hasUnsavedChanges != newValue else { return }
        hasUnsavedChanges = newValue
        unsavedChangesDidChange.send(newValue)
    }
}
