import AppKit
import SwiftUI
@testable import Trimato

extension CaptionImportCheck {
	static func movement(_ controller: ProjectController, _ undo: UndoManager) async throws {
		let track = controller.project.captionTrack!
		let cue = track.sortedCaptionCues[1]
		controller.movePlayheadToCaption(id: cue.id)
		precondition(controller.timelinePlayhead == cue.start)
		let pane = CaptionEditorWindowCoordinator(controller: controller)
		for save in [false, true] {
			pane.open(cue: cue)
			guard let session = pane.activeSession else { throw ExportProblem("Captioner did not open.") }
			if !save { try await inspect(session) }
			session.text = "Corrected"
			undo.beginUndoGrouping()
			if save { session.save() } else { session.cancel() }
			undo.endUndoGrouping()
			for _ in 0..<100 {
				if controller.timelineFocusRestoreTarget == .caption(cue.id) { break }
				try await Task.sleep(for: .milliseconds(5))
			}
			precondition(controller.timelineFocusRestoreTarget == .caption(cue.id))
			let edited = controller.project.captionCue(id: cue.id)!
			precondition(edited.start == cue.start && edited.end == cue.end)
			if !save { precondition(edited == cue); continue }
			precondition(edited.text == "Corrected" && !edited.isDraft)
			let output = try CaptionFileCodec.encode([edited], format: .webVTT)
			let reloaded = try CaptionFileCodec.decode(data: output, format: .webVTT)[0]
			precondition(reloaded.identifier == cue.identifier && reloaded.webVTTSettings == cue.webVTTSettings)
			undo.undo()
			precondition(controller.project.captionCue(id: cue.id) == cue)
			undo.redo()
			precondition(controller.project.captionCue(id: cue.id) == edited)
			undo.undo()
		}
		print("PASS edit, cancel, requested focus return, seek, save, Undo and Redo")
		let project = controller.project
		controller.activeTimelineTrackID = track.id
		let earliest = track.sortedCaptionCues[0]
		controller.timelinePlayhead = time(15)
		undo.beginUndoGrouping()
		controller.moveCaptionsToPlayhead(id: cue.id)
		undo.endUndoGrouping()
		precondition(controller.project.captionCue(id: cue.id)?.start == time(15))
		precondition(controller.project.captionCue(id: earliest.id) == earliest)
		undo.undo()
		let keyboard = TimelineKeyboardBridge.Coordinator()
		keyboard.bridge = TimelineKeyboardBridge(accessibilitySelection: nil, keyboardSelection: nil,
			movingClipID: nil, allowsCaptionSelection: true, perform: { action, target in
				if action == .toggleSelection, case .caption(let id) = target { controller.toggleTimelineSelection(id: id) }
			})
		for item in track.captionCues {
			let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
				windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)!
			precondition(keyboard.handleKey(key, voiceOver: true, editingText: true, currentAccessibilityFocus: .caption(item.id)) != nil)
			precondition(!controller.selectedEditingCaptionIDs.contains(item.id))
			precondition(keyboard.handleKey(key, voiceOver: true, editingText: false, currentAccessibilityFocus: .caption(item.id)) == nil)
		}
		precondition(controller.selectedEditingCaptionIDs.count == 2)
		undo.beginUndoGrouping()
		controller.moveCaptionsToPlayhead(id: cue.id)
		undo.endUndoGrouping()
		let group = controller.project.captionTrack!
		for item in track.captionCues {
			let moved = controller.project.captionCue(id: item.id)!
			precondition(moved.start == time(15) + (item.start - earliest.start) && moved.duration == item.duration)
		}
		undo.undo()
		precondition(controller.project.captionTrack == track)
		undo.redo()
		precondition(controller.project.captionTrack == group)
		controller.timelinePlayhead = time(89)
		controller.moveCaptionsToPlayhead(id: cue.id)
		precondition(controller.presentedError != nil && controller.project.captionTrack == group)
		controller.presentedError = nil
		undo.undo()
		controller.deselectAllEditingClips()
		print("PASS single and grouped movement, duration, spacing, bounds, Undo and Redo")
		pane.open(cue: cue)
		let edit = pane.activeSession!
		edit.start.input = "invalid"
		edit.save()
		precondition(edit.errorMessage != nil && pane.activeSession != nil)
		edit.start.input = "00:04.125"
		edit.end.input = "00:06.625"
		controller.timelinePlayhead = time(20)
		edit.moveToPlayhead()
		let movedRange = try edit.validatedRange()
		precondition(movedRange.start == time(20) && movedRange.duration == time(2.5))
		controller.timelinePlayhead = time(19)
		edit.setFromPlayhead(inPoint: true)
		controller.timelinePlayhead = time(23)
		edit.setFromPlayhead(inPoint: false)
		undo.beginUndoGrouping()
		edit.save()
		undo.endUndoGrouping()
		precondition(controller.project.captionCue(id: cue.id)?.start == time(19))
		precondition(controller.project.captionCue(id: cue.id)?.end == time(23))
		undo.undo()
		print("PASS Captioner typed timing, invalid input recovery, playhead boundaries and duration")
		var changed = cue
		changed.start = time(1)
		changed.end = changed.start + cue.duration
		undo.beginUndoGrouping()
		try controller.updateCaptionCue(changed)
		undo.endUndoGrouping()
		precondition(controller.project.captionTrack!.sortedCaptionCues.first == changed)
		undo.undo()
		precondition(controller.project.captionCue(id: cue.id) == cue)
		undo.beginUndoGrouping()
		try controller.deleteCaptionCue(id: cue.id)
		undo.endUndoGrouping()
		precondition(controller.project.captionCue(id: cue.id) == nil)
		undo.undo()
		precondition(controller.project.captionCue(id: cue.id) == cue)
		print("PASS direct model retiming, chronological reordering, deletion and undo")
		let audio = project.tracks.first { $0.kind == .audio }!
		let first = track.sortedCaptionCues[0]
		let cut = ProjectTimeRange(start: time(4), duration: time(2))
		let analysis = TrackSilenceAnalysis(project: project, trackID: audio.id, pauses: [cut])
		let edited = try analysis.edit(including: [0], scope: .wholeProject).project
		precondition(edited.captionCue(id: first.id)?.end == cut.start)
		precondition(edited.captionCue(id: cue.id)?.start == cue.start - cut.duration)
		let erase = TrackSilenceAnalysis(project: project, trackID: audio.id,
			pauses: [.init(start: time(3), duration: time(3))])
		let result = try erase.edit(including: [0], scope: .wholeProject).project
		precondition(result.captionCue(id: first.id) == nil)
		let linked = try analysis.edit(including: [0], scope: .linkedTracks).project
		print("PASS whole-project silence cut clips, removes and shifts cues. Linked-only caption start", linked.captionCue(id: cue.id)!.start.seconds)
		var timeline = ClipEditTimeline(sourceDuration: time(90).cmTime)
		try timeline.delete(editedRange: cut.cmTimeRange)
		var cutProject = project
		let remaining = timeline.sourceRanges().map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
		for clip in project.primaryTimeline { try cutProject.updateTrackClip(id: clip.id, segments: remaining) }
		print("Ordinary middle cut, duration", cutProject.nonCaptionDuration.seconds, "following cue", cutProject.captionCue(id: cue.id)!.start.seconds)
		for clip in cutProject.tracks.flatMap(\.clips) { try cutProject.trimTrackClipEnd(id: clip.id, at: time(6)) }
		print("After tail trim, media ends", cutProject.nonCaptionDuration.seconds, "last cue ends", cutProject.captionCue(id: cue.id)!.end.seconds)
		let points = VideoPlayerViewModel.orderedTimelinePoints(duration: time(90).cmTime, inMarker: nil, outMarker: nil)
		print("Uncut Cutting Board navigation points", points.map { $0.time.seconds })
	}

	static func inspectResults(_ report: CaptionImportReport) async throws {
		let host = NSHostingView(rootView: CaptionImportResultsView(report: report)
			.environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 480),
			styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = host
		defer { window.close() }
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(250))
		func read(_ node: NSObject, _ key: String) -> Any? {
			node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
		}
		func descendants(_ node: NSObject) -> [NSObject] {
			[node] + ((read(node, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(descendants)
		}
		let nodes = descendants(host)
		let table = nodes.first { ["AXOutline", "AXTable"].contains(read($0, "accessibilityRole") as? String ?? "") }
		let values = nodes.compactMap { read($0, "accessibilityValue") as? String }
		guard let table, values.contains(report.summary),
			(read(table, "accessibilityRows") as? [NSObject])?.count == report.rows.count else {
			throw ExportProblem("Missing import results or row count.")
		}
		precondition(!window.isVisible && !NSApp.isActive)
		print("PASS native import summary, table and row count")
	}

	static func inspect(_ session: CaptionEditorWindowSession) async throws {
		let host = NSHostingView(rootView: CaptionEditorView(session: session, focusRevision: 0, cancel: {})
			.environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 540),
			styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = host
		defer { window.close() }
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(250))
		func attribute(_ item: NSObject, _ key: String) -> Any? {
			item.responds(to: NSSelectorFromString(key)) ? item.value(forKey: key) : nil
		}
		func nodes(_ item: NSObject) -> [NSObject] {
			[item] + ((attribute(item, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(nodes)
		}
		var fields = Set<String>()
		for node in nodes(host) {
			let value = attribute(node, "accessibilityValue") as? String ?? ""
			if ["In Time", "Out Time", "Caption Text"].contains(value) {
				let targets = attribute(node, "accessibilityServesAsTitleForUIElements") as? [NSObject] ?? []
				let roles = targets.flatMap(nodes).compactMap { attribute($0, "accessibilityRole") as? String }
				precondition(targets.count == 1 && roles.contains(value == "Caption Text" ? "AXTextArea" : "AXTextField"))
				fields.insert(value)
			}
		}
		precondition(fields.count == 3)
		print("PASS three native Captioner label relationships")
		precondition(!window.isVisible && !NSApp.isActive)
	}
}
