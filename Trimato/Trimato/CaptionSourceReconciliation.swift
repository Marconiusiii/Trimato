import Foundation

nonisolated extension CaptionSource {
	// Prefer explicit WebVTT identifiers, then unchanged content, timing, or unique text.
	// Numeric SRT sequence numbers aren't identities. Insertions renumber subsequent cues.
	private func matched(_ incoming: [CaptionCue]) -> [CaptionCue] {
		var next = incoming
		var old = Set(baseline.indices)
		var new = Set(next.indices)
		func pair(_ a: Int, _ b: Int) {
			next[b].id = baseline[a].id
			old.remove(a)
			new.remove(b)
		}
		func match<Key: Hashable>(_ key: (CaptionCue) -> Key?) {
			var left: [Key: [Int]] = [:]
			var right: [Key: [Int]] = [:]
			for i in old { if let k = key(baseline[i]) { left[k, default: []].append(i) } }
			for i in new { if let k = key(next[i]) { right[k, default: []].append(i) } }
			for (k, a) in left where a.count == 1 {
				if let b = right[k], b.count == 1 { pair(a[0], b[0]) }
			}
		}
		match { $0.identifier }
		match { CaptionImportReport.Key($0) }
		match { ProjectTimeRange(start: $0.start, duration: $0.duration) }
		match { $0.text }
		// Match isolated replacements only between the same surviving neighbors.
		let oldIDs = baseline.map(\.id)
		let positions = Dictionary(next.indices.map { (next[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
		for i in old.sorted() {
			let before = i == 0 ? -1 : positions[oldIDs[i - 1]]
			let after = i + 1 == baseline.count ? next.count : positions[oldIDs[i + 1]]
			if let before, let after, after == before + 2, new.contains(before + 1) {
				pair(i, before + 1)
			}
		}
		return next
	}

	mutating func reconcile(_ incoming: [CaptionCue], timeline: inout [CaptionCue], editingID: UUID? = nil) {
		if baseline.count == incoming.count && zip(baseline, incoming).allSatisfy({ old, fresh in
			old.start == fresh.start && old.end == fresh.end && old.text == fresh.text &&
				old.identifier == fresh.identifier && old.webVTTSettings == fresh.webVTTSettings
		}) { return }
		var next = matched(incoming)
		// Keep the open editor's base intact until Save or Cancel. Other cues still update.
		if let editingID, let old = baseline.firstIndex(where: { $0.id == editingID }) {
			if let i = next.firstIndex(where: { $0.id == editingID }) { next[i] = baseline[old] }
			else { next.insert(baseline[old], at: min(old, next.count)) }
		}
		guard next != baseline else { return }
		guard trackID != nil else { baseline = next; return }
		let previous = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
		let updated = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
		var pending = Set(conflicts)
		var live = Set<UUID>()
		var result: [CaptionCue] = []
		for local in timeline {
			guard let original = previous[local.id] else { result.append(local); continue }
			live.insert(local.id)
			let file = updated[local.id]
			if file == original {
				result.append(local)
			} else if let file, file.start == original.start, file.end == original.end,
					  local.start != original.start || local.end != original.end,
					  local.text == original.text || local.text == file.text {
				var corrected = local
				corrected.text = file.text
				result.append(corrected)
				pending.remove(local.id)
			} else if local == original || local == file {
				if let file { result.append(file) }
				pending.remove(local.id)
			} else {
				result.append(local)
				pending.insert(local.id)
			}
		}
		var seen = Set(result.map(CaptionImportReport.Key.init))
		ignored.formIntersection(updated.keys)
		for cue in next where !live.contains(cue.id) {
			if ignored.contains(cue.id), previous[cue.id] == cue { continue }
			if let prior = previous[cue.id], !ignored.contains(cue.id) {
				if prior != cue { pending.insert(cue.id) }
				continue
			}
			if seen.insert(.init(cue)).inserted {
				result.append(cue)
				ignored.remove(cue.id)
			} else { ignored.insert(cue.id) }
		}
		for id in previous.keys where updated[id] == nil && !live.contains(id) { pending.remove(id) }
		conflicts = (result.map(\.id) + next.map(\.id)).filter { pending.remove($0) != nil }
		baseline = next
		timeline = result
	}
}

nonisolated extension TrimatoProject {
	mutating func syncCaptions(_ incoming: [CaptionCue], from id: UUID, editingID: UUID? = nil) {
		guard let index = captionSources.firstIndex(where: { $0.id == id }) else { return }
		if let track = tracks.firstIndex(where: { $0.id == captionSources[index].trackID && $0.kind == .captions && $0.recordingPurpose != .descriptionTranscript }) {
			let old = tracks[track].captionCues
			captionSources[index].reconcile(incoming, timeline: &tracks[track].captionCues, editingID: editingID)
			refreshCaptionConnections(previous: old, current: tracks[track].captionCues)
		} else {
			var empty: [CaptionCue] = []
			captionSources[index].trackID = nil
			captionSources[index].reconcile(incoming, timeline: &empty)
		}
	}
}
