import AVFoundation

nonisolated enum ExportKind: String, CaseIterable {
	case movie = "Video and Audio"
	case video = "Video Only"
	case audio = "Audio Only"
	case separate = "Individual Video and Audio Tracks"
}

nonisolated enum TrackDelivery: CaseIterable {
	case full, tracks, both

	func label(video: Bool) -> String {
		let name = video ? "Full Video" : "Full Mix"
		switch self {
		case .full: return name
		case .tracks: return "Individual Tracks"
		case .both: return name + " and Individual Tracks"
		}
	}
}

nonisolated enum ProjectTrackExport: Equatable, Sendable {
	case movie
	case video(UUID?)
	case audio(UUID?)

	var trackID: UUID? {
		switch self {
		case .movie: nil
		case .audio(let id), .video(let id): id
		}
	}

	var isAudio: Bool {
		if case .audio = self { return true }
		return false
	}

	static func tracks(_ project: TrimatoProject, video: Bool) -> [TimelineTrack] {
		project.orderedTimelineTracks.filter { $0.kind == (video ? .video : .audio) && $0.clips.contains { $0.visibleDuration.isPositive } }
	}

	func snapshot(_ project: TrimatoProject) throws -> TrimatoProject {
		if self == .movie { return project }
		var copy = project
		copy.tracks.removeAll { track in
			if track.kind == .captions { return isAudio || trackID != nil }
			return track.kind != (isAudio ? .audio : .video) || (trackID != nil && track.id != trackID)
		}
		guard copy.tracks.contains(where: { !$0.clips.isEmpty }) else { throw ExportProblem("Select a track containing media.") }
		if trackID != nil {
			for index in copy.tracks.indices { copy.tracks[index].isMuted = false }
		}
		let ids = Set(copy.tracks.map(\.id))
		let clips = Set(copy.tracks.flatMap(\.clips).map(\.id))
		copy.transitions.removeAll { !ids.contains($0.trackID) }
		copy.cutaways.removeAll { isAudio || (trackID != nil && !clips.contains($0.id)) }
		copy.primaryTimeline.removeAll { !clips.contains($0.id) }
		let used = Set(copy.tracks.flatMap(\.clips).map(\.assetID) + copy.cutaways.map(\.assetID))
		copy.media.removeAll { !used.contains($0.id) }
		return copy
	}
}

nonisolated struct ExportNames {
	private var used = Set<String>()

	static func clean(_ text: String) -> String {
		let trimmed = text.components(separatedBy: CharacterSet(charactersIn: "/:").union(.controlCharacters))
			.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
		var name = ""
		for character in trimmed {
			guard name.utf8.count + character.utf8.count <= 110 else { break }
			name.append(character)
		}
		return name
	}

	mutating func name(_ base: String, track: String?, ext: String) -> String {
		let suffix = track.map { " - " + Self.clean($0) } ?? ""
		let stem = Self.clean(base) + suffix
		var name = stem
		var number = 1
		while !used.insert(name.precomposedStringWithCanonicalMapping.lowercased()).inserted {
			number += 1
			name = "\(stem) \(number)"
		}
		return ext.isEmpty ? name : name + "." + ext
	}
}
