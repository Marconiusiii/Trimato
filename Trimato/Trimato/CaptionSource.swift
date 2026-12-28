import Foundation

nonisolated struct CaptionSource: Codable, Equatable, Identifiable, Sendable {
	let id: UUID
	var reference: MediaFileReference
	var name: String { URL(fileURLWithPath: reference.originalPath).lastPathComponent }
	var actionTitle: String {
		if !conflicts.isEmpty { return "Review Caption Changes" }
		return trackID == nil ? "Add Captions to Timeline" : "Show Captions in Timeline"
	}
	var trackID: UUID?
	// IDs connect the last file version to timeline cues, even after local timing edits.
	var baseline: [CaptionCue]
	var conflicts: [UUID] = []
	var ignored: Set<UUID> = []

	init(url: URL, folder: URL?, cues: [CaptionCue]) {
		id = UUID()
		reference = Self.reference(url, folder: folder)
		baseline = cues
	}

	static func reference(_ url: URL, folder: URL?) -> MediaFileReference {
		MediaFileReference(originalPath: url.standardizedFileURL.path,
			bookmarkData: try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
			projectRelativePath: folder.flatMap { MediaFileReference.relativePath(for: url, in: $0) })
	}

	mutating func detach() {
		trackID = nil
		conflicts = []
		ignored = []
		baseline = baseline.map { cue in
			var fresh = cue
			fresh.id = UUID()
			return fresh
		}
	}
}

nonisolated extension TrimatoProject {
	func captionSource(_ id: UUID) -> CaptionSource? { captionSources.first { $0.id == id } }

	var previewWithoutCaptionSources: ProjectPreviewInput {
		var snapshot = self
		snapshot.captionSources = []
		return ProjectPreviewInput(snapshot)
	}

	mutating func resolveCaptionConflict(sourceID: UUID, cueID: UUID, useFile: Bool) {
		guard let index = captionSources.firstIndex(where: { $0.id == sourceID }),
			captionSources[index].conflicts.contains(cueID),
			let track = tracks.firstIndex(where: { $0.id == captionSources[index].trackID }) else { return }
		if useFile {
			tracks[track].captionCues.removeAll { $0.id == cueID }
			if let cue = captionSources[index].baseline.first(where: { $0.id == cueID }) {
				tracks[track].captionCues.append(cue)
			}
		}
		captionSources[index].conflicts.removeAll { $0 == cueID }
	}
}
