import Foundation

// A cue may straddle several cuts. Keep the clip identities even when the
// displayed text can be joined back into one continuous caption.
private nonisolated struct CaptionSpan {
	var start: ProjectTime
	var end: ProjectTime
	var ids: [UUID]

	static func joined(_ spans: [Self]) -> [Self] {
		var result = [Self]()
		for span in spans.sorted(by: { $0.start < $1.start }) {
			if let i = result.indices.last, result[i].end >= span.start {
				result[i].end = max(result[i].end, span.end)
				for id in span.ids where !result[i].ids.contains(id) { result[i].ids.append(id) }
			} else {
				result.append(span)
			}
		}
		return result
	}
}

private nonisolated extension TimelineClip {
	func sourcePortions(of cue: CaptionCue) -> [ProjectTimeRange] {
		var cursor = timelineStart
		return segments.compactMap { segment in
			defer { cursor = cursor + segment.duration }
			let start = max(cursor, cue.start)
			let end = min(cursor + segment.duration, cue.end)
			guard start < end else { return nil }
			return ProjectTimeRange(start: segment.sourceRange.start + (start - cursor), duration: end - start)
		}
	}

	func spans(for cue: CaptionCue, from old: TimelineClip) -> [CaptionSpan] {
		guard assetID == old.assetID else { return [] }
		if segments.map(\.sourceRange) == old.segments.map(\.sourceRange) {
			let start = max(cue.start, old.timelineStart)
			let end = min(cue.end, old.timelineEnd)
			guard start < end else { return [] }
			return [CaptionSpan(start: timelineStart + (start - old.timelineStart),
				end: timelineStart + (end - old.timelineStart), ids: [id])]
		}
		let ranges = old.sourcePortions(of: cue)
		var cursor = timelineStart
		var spans = [CaptionSpan]()
		for segment in segments {
			let range = segment.sourceRange
			for retained in ranges {
				let start = max(range.start, retained.start)
				let end = min(range.end, retained.end)
				if start < end {
					spans.append(CaptionSpan(start: cursor + (start - range.start),
						end: cursor + (end - range.start), ids: [id]))
				}
			}
			cursor = cursor + segment.duration
		}
		return spans
	}
}

nonisolated struct CaptionConnectionOption: Identifiable, Equatable {
	let id: [UUID]
	let label: String
}

nonisolated extension TrimatoProject {
	func captionOptions(in range: ProjectTimeRange) -> [CaptionConnectionOption] {
		let excluded = Set(media.compactMap { $0.image != nil || $0.generator != nil ? $0.id : nil })
		var options = [CaptionConnectionOption]()
		for role in [TimelineTrackRole.primaryVideo, .primaryAudio, .additional] {
			for track in tracks where track.role == role && (track.kind == .video || track.kind == .audio) {
				let clips = track.sortedClips.filter {
					!excluded.contains($0.assetID) && $0.timelineStart < range.end && $0.timelineEnd > range.start
				}
				if clips.count > 1 {
					options.append(.init(id: clips.map(\.id), label: "\(track.name), \(clips.count) clips"))
				}
				for clip in clips {
					options.append(.init(id: [clip.id], label: "\(track.name), \(clip.displayName)"))
				}
			}
		}
		return options
	}

	func captionConnection(options: [CaptionConnectionOption], preferring ids: [UUID]?) -> [UUID] {
		if let ids, options.contains(where: { $0.id == ids }) { return ids }
		if let ids, let track = tracks.first(where: { track in track.clips.contains { ids.contains($0.id) } }) {
			let members = Set(track.clips.map(\.id))
			if let match = options.first(where: { $0.id.allSatisfy(members.contains) }) { return match.id }
		}
		return options.first?.id ?? []
	}

	mutating func connectCaption(_ cue: CaptionCue, to ids: [UUID]?) {
		let range = ProjectTimeRange(start: cue.start, duration: cue.duration)
		let selected = captionConnection(options: captionOptions(in: range), preferring: ids ?? captionConnections[cue.id])
		captionConnections[cue.id] = selected.isEmpty ? nil : selected
	}

	mutating func replaceFinalizedCaptions(_ finalized: [CaptionCue]) throws {
		let previous = captionTrack?.captionCues ?? []
		let parents = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
		try replaceCaptionCues(finalized)
		// The first part retains the passage ID. Further parts follow it until the next passage.
		var passage: [UUID]?
		for cue in finalized {
			if let old = parents[cue.id] {
				passage = old.isDraft ? captionConnections[old.id] : nil
				if !old.isDraft || cue.isDraft { continue }
			}
			connectCaption(cue, to: passage)
		}
	}

	private var captionAnchors: [TimelineClip] {
		let excluded = Set(media.compactMap { $0.image != nil || $0.generator != nil ? $0.id : nil })
		let video = tracks.first { $0.role == .primaryVideo }?.sortedClips.filter { !excluded.contains($0.assetID) } ?? []
		return video.isEmpty ? tracks.first { $0.role == .primaryAudio }?.sortedClips.filter { !excluded.contains($0.assetID) } ?? [] : video
	}

	func cuttingBoardCaptions(for clip: TimelineClip, preview: TimelineClip? = nil) -> [CaptionCue] {
		guard let cues = captionTrack?.captionCues else { return [] }
		let primary = captionAnchors.contains { $0.id == clip.id || $0.id == clip.linkedClipID }
		var result = [CaptionCue]()
		for cue in cues where cue.start < clip.timelineEnd && cue.end > clip.timelineStart {
			if let ids = captionConnections[cue.id] {
				guard ids.contains(clip.id) || ids.contains(where: { $0 == clip.linkedClipID }) else { continue }
			} else if !primary { continue }
			if let preview {
				for span in CaptionSpan.joined(preview.spans(for: cue, from: clip)) {
					var item = cue
					item.start = span.start
					item.end = span.end
					result.append(item)
				}
			} else {
				for range in clip.sourcePortions(of: cue) {
					var item = cue
					item.start = range.start
					item.end = range.end
					result.append(item)
				}
			}
		}
		return result
	}

	mutating func refreshCaptionConnections(previous: [CaptionCue], current: [CaptionCue]) {
		guard !captionConnections.isEmpty else { return }
		let live = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
		for cue in previous {
			guard let updated = live[cue.id] else {
				captionConnections.removeValue(forKey: cue.id)
				continue
			}
			if updated.start != cue.start || updated.end != cue.end {
				connectCaption(updated, to: captionConnections[cue.id])
			}
		}
	}

	mutating func followCaptionEdits(from before: TrimatoProject) {
		var children = [UUID: [TimelineClip]]()
		for i in primaryTimeline.indices where primaryTimeline[i].captionParentID != nil {
			primaryTimeline[i].captionParentID = nil
		}
		for ti in tracks.indices {
			for ci in tracks[ti].clips.indices {
				if let parent = tracks[ti].clips[ci].captionParentID {
					tracks[ti].clips[ci].captionParentID = nil
					children[parent, default: []].append(tracks[ti].clips[ci])
				}
			}
		}
		guard let index = tracks.firstIndex(where: { $0.kind == .captions && $0.recordingPurpose != .descriptionTranscript }) else {
			captionConnections.removeAll()
			return
		}
		guard let previous = before.captionTrack?.captionCues, !previous.isEmpty else { return }
		let current = tracks[index].captionCues
		if current != previous { refreshCaptionConnections(previous: previous, current: current) }
		let old = Dictionary(before.tracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
		let new = Dictionary(tracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
		let changed = Set(old.values.compactMap { clip -> UUID? in
			guard let next = new[clip.id], next.timelineStart == clip.timelineStart,
				next.segments.map(\.sourceRange) == clip.segments.map(\.sourceRange), next.assetID == clip.assetID, children[clip.id] == nil else { return clip.id }
			return nil
		})
		guard !changed.isEmpty else { return }
		let anchors = before.captionAnchors
		let original = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
		var result = [CaptionCue]()
		for cue in current {
			guard original[cue.id] == cue else { result.append(cue); continue }
			let ids = before.captionConnections[cue.id] ?? anchors.filter {
				$0.timelineStart < cue.end && $0.timelineEnd > cue.start
			}.map(\.id)
			guard !changed.isDisjoint(with: ids) else { result.append(cue); continue }
			var retained = [CaptionSpan]()
			var copies = [CaptionSpan]()
			for id in ids {
				guard let source = old[id] else { continue }
				if let next = new[id] { retained += next.spans(for: cue, from: source) }
				for child in children[id] ?? [] {
					let parts = child.spans(for: cue, from: source)
					if new[id] == nil { retained += parts } else { copies += parts }
				}
			}
			captionConnections.removeValue(forKey: cue.id)
			let pieces = CaptionSpan.joined(retained)
			for (i, span) in (pieces + CaptionSpan.joined(copies)).enumerated() {
				var item = cue
				if i > 0 || pieces.isEmpty { item.id = UUID() }
				item.start = max(.zero, span.start)
				item.end = span.end
				guard item.start < item.end else { continue }
				captionConnections[item.id] = span.ids
				result.append(item)
			}
		}
		tracks[index].captionCues = result.sorted { $0.start < $1.start }
	}
}
