import Combine
import Foundation
import SwiftUI

nonisolated enum MediaRelinking {
    static func mismatch(selected: String, original: String, reason: String) -> String {
        "\"\(selected)\" cannot relink \"\(original)\". \(reason) Choose the original \"\(original)\" or a complete copy."
    }

    static func replacement(_ candidate: MediaAssetRecord, for asset: MediaAssetRecord,
                            requiredEnd: ProjectTime) throws -> MediaAssetRecord {
        let original = URL(fileURLWithPath: asset.originalPath).lastPathComponent
        func reject(_ reason: String) throws -> Never {
            throw QuitDraftError(message: mismatch(selected: URL(fileURLWithPath: candidate.originalPath).lastPathComponent,
                                                   original: original, reason: reason))
        }
        var result = candidate
        if asset.image != nil {
            guard candidate.image != nil else { try reject("The selected file is not a supported image.") }
            result.image = asset.image
            result.duration = asset.duration
        } else {
            guard candidate.image == nil else { try reject("The selected file is an image, but this source requires audio or video.") }
            if asset.hasVideo && !candidate.hasVideo { try reject("The selected file has no video, but this source requires video.") }
            if asset.hasAudio && !candidate.hasAudio { try reject("The selected file has no audio, but this source requires audio.") }
            if candidate.duration < requiredEnd { try reject("The selected file is too short for the saved edits.") }
        }
        result.id = asset.id
        result.name = asset.name
        result.sourceEdit = asset.sourceEdit
        result.recordingPurpose = asset.recordingPurpose
        return result
    }

    /// Prefer a unique matching path suffix when repeated filenames occur in different folders.
    static func match(originalPath: String, files: [URL]) throws -> URL {
        let original = URL(fileURLWithPath: originalPath).standardizedFileURL.pathComponents
        let candidates = files.filter { $0.lastPathComponent == original.last }
        guard !candidates.isEmpty else { throw QuitDraftError(message: "File not found. Choose a folder containing the original file.") }
        let scored = candidates.map { url in
            (url, zip(original.reversed(), url.standardizedFileURL.pathComponents.reversed()).prefix { $0 == $1 }.count)
        }
        let bestScore = scored.map(\.1).max() ?? 0
        let best = scored.filter { $0.1 == bestScore }
        guard best.count == 1 else {
            throw QuitDraftError(message: "Multiple matching files found. Use Relink Media to choose the original file.")
        }
        return best[0].0
    }

    static func uniqueMatch(for asset: MediaAssetRecord, among missing: [MediaAssetRecord], files: [URL]) throws -> URL {
        let match = try match(originalPath: asset.originalPath, files: files)
        let original = URL(fileURLWithPath: asset.originalPath).standardizedFileURL
        for other in missing where other.id != asset.id {
            guard URL(fileURLWithPath: other.originalPath).standardizedFileURL != original else { continue }
            if let otherMatch = try? Self.match(originalPath: other.originalPath, files: files), otherMatch == match {
                throw QuitDraftError(message: "This file matches more than one missing source. Use Relink Media to choose each original file.")
            }
        }
        return match
    }

    @concurrent static func files(in folder: URL) async throws -> [URL] {
        var scanError: Error?
        guard let enumerator = FileManager.default.enumerator(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in
                scanError = error
                return false
            }) else {
            throw QuitDraftError(message: "The folder could not be read. Choose a folder you have permission to open.")
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true, values.isSymbolicLink != true { files.append(url) }
        }
        if scanError != nil {
            throw QuitDraftError(message: "The folder search could not be completed. Check permission to open its subfolders, then choose the folder again.")
        }
        return files
    }
}

@MainActor
final class FolderRelinkSession: ObservableObject, Identifiable {
    let id = UUID()
    @Published var status = "Searching for missing media"
    @Published var issues: [String] = []
    @Published var isRunning = true
    var task: Task<Void, Never>?
}

struct FolderRelinkSheet: View {
    @ObservedObject var session: FolderRelinkSession
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Relink Media Folder").font(.headline).accessibilityAddTraits(.isHeader)
            Text(session.status)
            if session.isRunning { ProgressView() }
            if !session.issues.isEmpty {
                Text("Unresolved sources").font(.headline).accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(session.issues.enumerated()), id: \.offset) { _, issue in
                            Text(issue).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 260)
            }
            HStack {
                Spacer()
                Button(session.isRunning ? "Cancel" : "Close") {
                    if session.isRunning { session.task?.cancel() }
                    else { close() }
                }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 500).interactiveDismissDisabled()
    }
}
