import AppKit
import AVFoundation
@testable import Trimato

// Compile with CaptionMovementCheck, CaptionSourceCheck and CaptionRoundTripCheck. Optional arguments:
// media URL path, source start in seconds, retained seconds, then SRT or VTT paths.
@main @MainActor
struct CaptionImportCheck {
	static func time(_ seconds: Double) -> ProjectTime { ProjectTime(seconds: seconds) }

	static func main() async throws {
		NSApplication.shared.setActivationPolicy(.prohibited)
		setbuf(stdout, nil)
		let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		print("Test directory", root.path)
		guard CommandLine.arguments.dropFirst().prefix(while: { $0 != "-importedFileHandling" }).dropFirst(3)
			.allSatisfy({ $0 == "--no-render" || CaptionFileFormat.format(for: URL(fileURLWithPath: $0)) != nil }) else {
			throw ExportProblem("Provide only SRT or WebVTT files after the media range.")
		}
		let args = Array(CommandLine.arguments.dropFirst().prefix { $0 != "-importedFileHandling" })
		guard args.isEmpty || (args.count >= 3 && Double(args[1]) != nil && Double(args[2]) != nil) else {
			throw ExportProblem("Pass a media path, source start and duration in seconds, followed by optional caption paths.")
		}
		let media = args.first.map { URL(fileURLWithPath: $0) }
		let offset = args.isEmpty ? 0 : Double(args[1])!
		let length = args.isEmpty ? 90 : Double(args[2])!
		var project = TrimatoProject(name: "Caption check")
		let duration = if let media { try await AVURLAsset(url: media).load(.duration).seconds } else { length }
		guard offset >= 0, length > 0, offset + length <= duration + 0.001 else { throw ExportProblem("Invalid media range.") }
		let picture = if let media { try await !AVURLAsset(url: media).loadTracks(withMediaType: .video).isEmpty } else { true }
		let asset = MediaAssetRecord(name: "Test", originalPath: media?.path ?? "", duration: time(duration),
			naturalWidth: picture ? 640 : 0, naturalHeight: picture ? 360 : 0, frameRate: picture ? 25 : 0,
			hasAudio: true, sourceEdit: [], playbackMode: .nativePassthrough)
		project.format = ProjectFormat(mode: .custom, width: 640, height: 360, frameRate: 25)
		project.media = [asset]
		func clip() -> TimelineClip {
			TimelineClip(assetID: asset.id, name: "Test", segments: [SourceSegment(sourceRange:
				ProjectTimeRange(start: time(offset), duration: time(length)))])
		}
		project.primaryTimeline = [clip()]
		project.synchronizeLegacyTimelineToTracks()
		print("Source", duration, "start", offset, "retained", length)
		if args.count == 3, let media, picture {
			try await shortMovie(project, media, root)
		} else if args.isEmpty {
			if ImportedFileHandling.preference() == .ask {
				try await importChoices(project, root)
			} else {
				try await fixtures(project, root)
				try await linkedSources(project, root)
			}
		} else {
			var failed = false
			for path in args.dropFirst(3) where path != "--no-render" {
				let file = URL(fileURLWithPath: path)
				do {
					let controller = testController(project)
					try await load([file], controller)
					if let error = controller.presentedError {
						failed = true
						print("REJECTED", file.lastPathComponent, error.message)
						continue
					}
					let decoded = try await ProjectImportCoordinator.importCaptionCues(at: file)
					precondition(controller.pendingCaptionImport == nil, "Unexpected correction request")
					print("Decoded", file.lastPathComponent, decoded.count, decoded.first!.start.seconds, decoded.last!.end.seconds)
					guard let track = controller.project.captionTrack else { throw ExportProblem("No captions track") }
					precondition(track.captionCues.count == decoded.count)
					precondition(zip(track.captionCues, decoded).allSatisfy { same($0, $1) })
					let points = ProjectPlayerViewModel.editPoints(in: controller.project, trackID: track.id)
					let starts = Set(points.filter { $0.captionText != nil }.map(\.time))
					precondition(starts == Set(decoded.map(\.start)))
					print("PASS project import and navigation", starts.count, "distinct starts")
					let folder = root.appendingPathComponent(file.lastPathComponent)
					try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
					try await roundTrip(controller.project, folder)
					try await workshopLink(project, file, folder)
					if picture && path == args[3] && !args.contains("--no-render") {
						try await render(controller.project, media!, folder)
					}
				} catch {
					failed = true
					print("FAIL", file.lastPathComponent, error)
				}
			}
			if failed { exit(1) }
		}
		precondition(!NSApp.isActive)
	}

	static func testController(_ project: TrimatoProject) -> ProjectController {
		ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _, _, _ in })
	}

	static func load(_ files: [URL], _ controller: ProjectController, cancel: Bool = false) async throws {
		controller.pendingCaptionImport = nil
		controller.presentedError = nil
		controller.importFiles(at: files)
		if cancel { controller.cancelImport() }
		for _ in 0..<2000 {
			if !controller.isImporting { return }
			try await Task.sleep(for: .milliseconds(10))
		}
		throw ExportProblem("Timed out importing captions.")
	}

	static func fixtures(_ project: TrimatoProject, _ root: URL) async throws {
		func write(_ name: String, _ text: String) throws -> URL {
			let url = root.appendingPathComponent(name)
			try Data(text.utf8).write(to: url)
			return url
		}
		let srt = try write("words.SRT", "1\r\n00:00:03,125 --> 00:00:05,875\r\nCafé\r\n第二行\r\n")
		let vtt = try write("words.vtt", "WEBVTT\n\nspeaker1\n00:07.100 --> 00:10.000 line:80% align:start\nHello &amp; welcome\n")
		let bad = try write("broken.vtt", "WEBVTT\n\n00:12.000 --> 00:11.000\nInvalid\n")
		let late = try write("late.srt", "1\n00:01:29,000 --> 00:01:32,000\nPast the end\n")
		let c = testController(project)
		try await load([srt], c, cancel: true)
		precondition(c.project.captionTrack == nil)
		for file in [bad, late] {
			try await load([file], c)
			precondition(c.pendingCaptionImport?.rows.count == 1 && c.project.captionTrack == nil)
		}
		let undo = UndoManager()
		undo.groupsByEvent = false
		c.installUndoManager(undo)
		undo.beginUndoGrouping()
		try await load([srt, vtt, bad], c)
		undo.endUndoGrouping()
		precondition(c.pendingCaptionImport?.rows.count == 1 && c.project.captionTrack?.captionCues.count == 2)
		let original = c.project.captionTrack!
		precondition(original.name == "Captions" && original.captionCues[0].text == "Café\n第二行")
		undo.undo()
		precondition(c.project.captionTrack == nil)
		undo.redo()
		precondition(c.project.captionTrack == original)
		print("PASS cancellation, recovery, invalid timing, mixed import, one track, Undo and Redo")
		undo.beginUndoGrouping()
		try await load([srt], c)
		undo.endUndoGrouping()
		precondition(c.pendingCaptionImport == nil && c.project.captionTrack == original)
		let recover = try write("recover.vtt", "WEBVTT\n\n00:00.000 --> 00:00.000\nOne\n\n00:00.000 --> 00:01.000\nTwo\n\n00:01.000 --> 00:01.000\nThree\n\n00:04.000 --> 00:04.000\nOrphan\n\n00:08.000 --> 00:07.000\nBackward\n\n00:12.000 --> 00:13.000\nLast")
		let recovered = testController(project)
		try await load([recover], recovered)
		precondition(recovered.project.captionTrack?.captionCues.map(\.text) == ["One Two Three", "Last"])
		guard let report = recovered.pendingCaptionImport else { throw ExportProblem("Missing repair queue") }
		precondition(report.rows.map(\.issue.number) == [4, 5])
		let editor = CaptionEditorWindowCoordinator(controller: recovered)
		var returns = 0
		editor.review(report) { returns += 1 }
		let first = editor.activeSession!
		precondition(first.text == "Orphan" && !first.hasPendingQuitEdits)
		try await inspect(first)
		first.save()
		precondition(first.errorMessage != nil && editor.activeSession === first)
		recovered.timelinePlayhead = time(6)
		first.setFromPlayhead(inPoint: false)
		first.text = "Recovered"
		first.save()
		let second = editor.activeSession!
		precondition(second.text == "Backward" && second.start.value == time(8) && second.end.value == time(7))
		precondition(recovered.project.captionTrack?.captionCues.last?.text == "Recovered")
		precondition(recovered.project.captionTrack?.captionCues.last?.isDraft == false)
		second.advanceReview?()
		for _ in 0..<10 where returns == 0 { await Task.yield() }
		precondition(returns == 1 && editor.activeSession == nil && recovered.project.captionTrack?.captionCues.count == 3)
		let correctionFolder = root.appendingPathComponent("Corrected")
		try FileManager.default.createDirectory(at: correctionFolder, withIntermediateDirectories: true)
		try await roundTrip(recovered.project, correctionFolder)
		editor.review(report) {}
		recovered.installCaptionEditorActions(open: {}, close: { [weak editor] in editor?.close() })
		editor.activeSession?.text = "Changed"
		recovered.requestCloseToolPane()
		precondition(recovered.isConfirmingToolClose)
		recovered.cancelToolCloseReview()
		recovered.finishToolCloseReview()
		precondition(editor.activeSession?.text == "Changed")
		recovered.requestCloseToolPane()
		recovered.discardToolChanges()
		recovered.finishToolCloseReview()
		precondition(editor.activeSession == nil && recovered.project.captionTrack?.captionCues.count == 3)
		let malformed = try write("missing.vtt", "WEBVTT\n\nspeaker\nbad --> 00:11.000 line:80%\nOriginal text\n\n2\nMissing times\n")
		try await load([malformed], recovered)
		editor.review(recovered.pendingCaptionImport!) {}
		let missing = editor.activeSession!
		precondition(missing.start.value == nil && missing.end.value == time(11) && missing.text == "Original text")
		missing.start.input = "9"
		missing.save()
		precondition(recovered.project.captionTrack?.captionCues.last?.webVTTSettings == "line:80%")
		precondition(editor.activeSession?.text == "Missing times")
		editor.activeSession?.advanceReview?()
		let repaired = try write("joined.vtt", "WEBVTT\n\n00:00.000 --> 00:00.000\nOne\n\n00:00.000 --> 00:01.000\nTwo")
		var messages: [String] = []
		let quiet = ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _, _, info in
			if let message = info[.announcement] as? String {
				precondition((info[.priority] as? Int) == NSAccessibilityPriorityLevel.high.rawValue)
				messages.append(message)
			}
		})
		try await load([repaired], quiet)
		quiet.finishCaptionAnnouncement()
		precondition(messages.isEmpty)
		quiet.finishProjectSourceImportFocus()
		quiet.finishCaptionAnnouncement()
		quiet.finishCaptionAnnouncement()
		precondition(quiet.pendingCaptionImport == nil && messages.last == "Imported 1 caption.")
		messages.removeAll()
		try await load([repaired], quiet)
		quiet.finishCaptionAnnouncement()
		precondition(messages.isEmpty)
		quiet.finishProjectSourceImportFocus()
		quiet.finishCaptionAnnouncement()
		quiet.finishCaptionAnnouncement()
		precondition(quiet.pendingCaptionImport == nil && messages == ["This caption is already in the project."])
		try await load([repaired, srt], quiet)
		quiet.finishProjectSourceImportFocus()
		quiet.finishCaptionAnnouncement()
		precondition(quiet.pendingCaptionImport == nil && messages.last == "Imported 1 caption. Skipped 1 duplicate caption.")
		print("PASS correction, playhead, skip, stop, missing times, one completion announcement")
		print("PASS duplicate prevention, zero-duration text recovery, partial import, issue reporting")
		let overlap = try write("overlap.vtt", "WEBVTT\n\n00:01.000 --> 00:04.000\nOne\n\n00:01.000 --> 00:05.000\nTwo\n\n00:03.500 --> 00:06.000\nThree\n")
		let simultaneous = testController(project)
		try await load([overlap], simultaneous)
		let overlapTrack = simultaneous.project.captionTrack!
		let overlapPoints = ProjectPlayerViewModel.editPoints(in: simultaneous.project, trackID: overlapTrack.id)
		print("Overlapping captions", overlapTrack.captionCues.count, "labeled points", overlapPoints.filter { $0.captionText != nil }.count)
		let noMedia = testController(TrimatoProject())
		try await load([srt], noMedia)
		print("No timeline media:", noMedia.presentedError?.message ?? "Accepted")
		let noted = try write("identifier.vtt", "WEBVTT\n\nNOTEBOOK\n00:01.000 --> 00:02.000\nFirst\n\n00:02.000 --> 00:03.000\nSecond\n")
		let identified = testController(project)
		try await load([noted], identified)
		precondition(identified.project.captionTrack?.captionCues.first?.identifier == "NOTEBOOK")
		let mixed = testController(project)
		_ = try mixed.addCaptionCue(start: time(12), end: time(16), text: "Written here")
		let id = mixed.project.captionTrack!.id
		try await load([srt, vtt], mixed)
		precondition(mixed.project.captionTrack?.id == id && mixed.project.tracks.filter { $0.kind == .captions }.count == 1)
		let imported = mixed.project.captionTrack!.captionCues.filter { !$0.isDraft }
		precondition(imported.count == 2)
		let draftSession = ExporterSession(.captions, origin: nil, name: "Draft", project: mixed.project, urls: [:])
		do { _ = try draftSession.jobs(); preconditionFailure("Draft export unexpectedly accepted") } catch { print("PASS draft export blocked") }
		mixed.finalizeCaptions()
		precondition(mixed.project.captionTrack!.captionCues.allSatisfy { !$0.isDraft })
		precondition(imported.allSatisfy { mixed.project.captionCue(id: $0.id) == $0 })
		print("PASS Captioner first, reused track, imported captions unchanged by finalization")
		try await roundTrip(mixed.project, root)
		try await movement(c, undo)
	}
}
