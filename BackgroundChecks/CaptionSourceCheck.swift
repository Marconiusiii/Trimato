import AppKit
import SwiftUI
@testable import Trimato

extension CaptionImportCheck {
	static func waitFor(_ action: String, _ check: () -> Bool) async throws {
		for _ in 0..<160 {
			if check() { return }
			try await Task.sleep(for: .milliseconds(40))
		}
		throw ExportProblem("Timed out waiting for \(action)")
	}

	static func monitor(_ controller: ProjectController) -> Task<Void, Never> {
		let watch = controller.captionWatches.first!
		return Task {
			await watch.observe { update in controller.receiveCaptionUpdate(update, watch: watch) }
		}
	}

	static func workshopLink(_ project: TrimatoProject, _ input: URL, _ folder: URL) async throws {
		let file = folder.appendingPathComponent(input.lastPathComponent)
		try FileManager.default.copyItem(at: input, to: file)
		let controller = testController(project)
		try await load([file], controller)
		let track = controller.project.captionTrack!
		let observer = monitor(controller)
		defer { observer.cancel() }
		let source = try String(contentsOf: file, encoding: .utf8)
		let sample = track.sortedCaptionCues.first { $0.text.count > 15 && source.contains($0.text) }!
		let range = source.range(of: sample.text)!
		let updated = source.replacingCharacters(in: range, with: "External workshop correction")
		try updated.write(to: file, atomically: true, encoding: .utf8)
		try await waitFor("workshop update") { controller.project.captionCue(id: sample.id)?.text == "External workshop correction" }
		precondition(controller.project.captionTrack?.captionCues.count == track.captionCues.count)
		precondition(controller.project.captionSources.count == 1)
		precondition(controller.project.visibleCaptionCues.contains { $0.id == sample.id && $0.text == "External workshop correction" })
		precondition(ProjectPlayerViewModel.editPoints(in: controller.project, trackID: track.id).contains {
			$0.time == sample.start && $0.captionText == "External workshop correction"
		})
		try await load([file], controller)
		precondition(controller.project.captionSources.count == 1 && controller.project.captionTrack?.captionCues.count == track.captionCues.count)
		precondition(controller.captionImportMessage == "All \(track.captionCues.count.formatted()) captions are already in this project.")
		let out = folder.appendingPathComponent("Edited")
		try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
		try await roundTrip(controller.project, out)
		print("PASS linked workshop correction and export", file.lastPathComponent)
	}

	static func importChoices(_ project: TrimatoProject, _ root: URL) async throws {
		let file = root.appendingPathComponent("Choices.vtt")
		try "WEBVTT\n\n00:01.000 --> 00:02.000\nSample\n".write(to: file, atomically: true, encoding: .utf8)
		let c = testController(project)
		for choice: ImportedFileHandling? in [nil, .move, .keep] {
			c.importFiles(at: [file])
			try await waitFor("import handling") { c.mediaFiles.prompt == .imported }
			c.mediaFiles.chooseImport(choice)
			c.mediaFiles.promptDismissed()
			try await waitFor("import choice") { !c.isImporting }
			if choice == .move {
				precondition(c.presentedError?.title == "Save Project First")
				c.presentedError = nil
			}
			precondition(c.project.captionSources.count == (choice == .keep ? 1 : 0))
		}
		try await load([file], c)
		precondition(c.project.captionSources.count == 1)
		let folder = root.appendingPathComponent("Clips")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		let id = c.project.captionSources[0].id
		let result = try await MediaFileTransfer.prepare([id: file], in: folder) { _ in }
		c.installMediaLocations(result.destinations, projectFolder: root)
		let reference = c.project.captionSources[0].reference
		precondition(reference.projectRelativePath == "Clips/Choices.vtt" && reference.resolve(folder: root) == result.destinations[id])
		print("PASS Ask Each Time, Cancel, unsaved Move, Keep, duplicate, verified transfer and project-relative caption path")
	}

	static func checkReveal(_ controller: ProjectController, _ id: UUID, _ expected: URL) async throws {
		precondition(controller.canShowInFinder(id))
		var destinations: [URL] = []
		controller.showInFinder(id) { destinations = $0 }
		try await waitFor("Finder selection") { !destinations.isEmpty }
		precondition(destinations.map(\.standardizedFileURL) == [expected.standardizedFileURL])
	}

	static func finderSources(_ project: TrimatoProject, _ root: URL) async throws {
		var sample = project
		sample.media = []
		for name in ["Movie.mp4", "Music.m4a", "Image.png", "Voicer.wav", "Describer.wav", "Sequence.mov", "Generated", "Embedded", "Missing.mov"] {
			var asset = project.media[0]
			asset.id = UUID()
			asset.name = name
			asset.originalPath = root.appendingPathComponent(name).path
			switch name {
			case "Movie.mp4": asset.proxyCacheKey = UUID()
			case "Image.png": asset.image = ImageAppearance()
			case "Voicer.wav": asset.recordingPurpose = .voiceOver
			case "Describer.wav": asset.recordingPurpose = .audioDescription
			case "Generated": asset.generator = GeneratorDefinition()
			case "Embedded": asset.embeddedFreezeFramePNG = Data([0])
			default: break
			}
			if name != "Missing.mov" { try Data().write(to: URL(fileURLWithPath: asset.originalPath)) }
			sample.media.append(asset)
		}
		let controller = testController(sample)
		try await waitFor("media availability") { controller.mediaFiles.missingIDs.contains(sample.media.last!.id) }
		for asset in sample.media.prefix(6) {
			try await checkReveal(controller, asset.id, URL(fileURLWithPath: asset.originalPath))
		}
		for asset in sample.media.suffix(3) { precondition(!controller.canShowInFinder(asset.id)) }
		precondition(!controller.canShowInFinder(sample.id))
		let late = sample.media[0]
		try FileManager.default.moveItem(at: URL(fileURLWithPath: late.originalPath), to: root.appendingPathComponent("Renamed.mp4"))
		controller.showInFinder(late.id) { _ in preconditionFailure("Revealed missing file") }
		try await waitFor("file moved after menu opened") { controller.presentedError?.title == "File Not Found" }
		print("PASS Finder destinations, proxy exclusion, embedded and generated items, missing files and stale menus")
	}

	static func inspectSource(_ controller: ProjectController) async throws {
		let view = ProjectSourceOutlineView(controller: controller, selection: .constant(.timeline(controller.project.id)),
			openClipEditor: { _ in preconditionFailure("Caption opened as playable media") },
			requestNewFolder: {}, requestRenameFolder: { _ in }, requestDeleteAsset: { _ in },
			requestNewTrack: { _, _ in }, focusRequest: .init())
		let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = host
		defer { window.close() }
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(200))
		func descendants(_ node: NSView) -> [NSView] { [node] + node.subviews.flatMap(descendants) }
		guard let outline = descendants(host).compactMap({ $0 as? NSOutlineView }).first else { throw ExportProblem("Missing native outline") }
		outline.expandItem(nil, expandChildren: true)
		let rows = (0..<outline.numberOfRows).compactMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSButton }
		guard let caption = rows.first(where: { $0.title == "Linked.vtt" }) else { throw ExportProblem("Missing caption row") }
		let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
			windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
		let titles = caption.menu(for: event)?.items.map(\.title) ?? []
		precondition(titles.prefix(2).elementsEqual(["Show Captions in Timeline", "Show in Finder"]))
		guard caption.image != nil, (caption.accessibilityValue() as? String) == "Caption" else {
			throw ExportProblem("Missing caption icon or accessibility value. \(String(describing: caption.accessibilityValue()))")
		}
		precondition(!window.isVisible && !NSApp.isActive)
		print("PASS native Project Source caption row, name, icon and accessibility value")
	}

	static func linkedSources(_ project: TrimatoProject, _ root: URL) async throws {
		let url = root.appendingPathComponent("Linked.vtt")
		let initial = "WEBVTT\n\n00:01.000 --> 00:02.000\nAlpha\n\n00:04.000 --> 00:05.000\nBravo\n"
		try initial.write(to: url, atomically: true, encoding: .utf8)
		let c = testController(project)
		try await load([url], c)
		let source = c.project.captionSources[0]
		let id = source.id
		let track = c.project.captionTrack!
		let first = track.captionCues[0].id
		precondition(ProjectSourceItem.hierarchy(for: c.project).item(withID: .asset(id))?.name == "Linked.vtt")
		try await inspectSource(c)
		try await checkReveal(c, id, url)
		try await finderSources(project, root)
		var legacy = c.project
		legacy.captionSources = []
		let old = testController(legacy)
		try await load([url], old)
		precondition(old.project.captionSources.first?.baseline.first?.id == first && old.project.captionTrack == track)
		let input = try CaptionFileCodec.decode(data: Data(initial.replacingOccurrences(of: "Alpha", with: "File").replacingOccurrences(of: "Bravo", with: "Updated").utf8), format: .webVTT)
		let oldID = old.project.captionSources.first!.id
		old.setCaptionEditorOpen(true, editingID: first)
		old.receiveCaptionUpdate(.captions(input), watch: old.captionWatches.first!)
		precondition(old.project.captionCue(id: first)?.text == "Alpha" && old.project.captionTrack?.captionCues.last?.text == "Updated")
		old.setCaptionEditorOpen(false)
		old.receiveCaptionUpdate(.captions(input), watch: old.captionWatches.first!)
		precondition(old.project.captionCue(id: first)?.text == "File" && old.project.captionTrack?.captionCues.count == 2)
		old.removeCaptionSource(oldID)
		precondition(old.project.captionSources.isEmpty && old.project.captionTrack?.captionCues.count == 2)
		print("PASS link existing project and isolate open caption from unrelated live edits")
		let observer = monitor(c)
		defer { observer.cancel() }
		try await Task.sleep(for: .milliseconds(350))
		let changed = initial.replacingOccurrences(of: "Alpha", with: "Apple")
		let handle = try FileHandle(forWritingTo: url)
		try handle.write(contentsOf: Data(changed.utf8))
		try handle.close()
		try await waitFor("in-place save") { c.project.captionCue(id: first)?.text == "Apple" }
		let advanced = changed.replacingOccurrences(of: "00:01.", with: "00:00.") + "\n00:06.000 --> 00:08.000\nCharlie\n"
		try advanced.write(to: url, atomically: true, encoding: .utf8)
		try await waitFor("replacement save") { c.project.captionCue(id: first)?.start == .zero && c.project.captionTrack?.captionCues.count == 3 }
		let before = c.project
		try "WEBVTT\n\nbad".write(to: url, atomically: true, encoding: .utf8)
		try await waitFor("invalid file") { c.invalidCaptionSources.contains(id) }
		precondition(c.project == before)
		let moved = root.appendingPathComponent("Moved.vtt")
		try FileManager.default.moveItem(at: url, to: moved)
		try await waitFor("missing file") { c.missingCaptionSources.contains(id) }
		precondition(!c.canShowInFinder(id))
		precondition(c.project == before)
		try advanced.write(to: url, atomically: true, encoding: .utf8)
		try await waitFor("restored file") { !c.missingCaptionSources.contains(id) && !c.invalidCaptionSources.contains(id) }
		var edit = c.project.captionCue(id: first)!
		edit.text = "Local"
		try c.updateCaptionCue(edit)
		let conflict = advanced.replacingOccurrences(of: "Apple", with: "External").replacingOccurrences(of: "Bravo", with: "Second")
		try conflict.write(to: url, atomically: true, encoding: .utf8)
		try await waitFor("conflict") { c.project.captionSource(id)?.conflicts == [first] }
		precondition(c.project.captionCue(id: first)?.text == "Local" && c.project.captionTrack?.captionCues[1].text == "Second")
		c.resolveCaption(id, cueID: first, useFile: false)
		precondition(c.project.captionCue(id: first)?.text == "Local")
		try initial.write(to: url, atomically: true, encoding: .utf8)
		try await waitFor("deletion") { c.project.captionTrack?.captionCues.count == 2 }
		c.resolveCaption(id, cueID: first, useFile: true)
		precondition(c.project.captionCue(id: first)?.text == "Alpha")
		observer.cancel()
		await observer.value
		print("PASS direct and atomic saves, timing, additions, deletion, invalid, missing, restore and conflict choices")
		let restored = try JSONDecoder().decode(TrimatoProject.self, from: ProjectDocument.manifestData(for: c.project))
		try changed.write(to: url, atomically: true, encoding: .utf8)
		let reopened = testController(restored)
		let watching = monitor(reopened)
		try await waitFor("reopening") { reopened.project.captionCue(id: first)?.text == "Apple" }
		watching.cancel()
		await watching.value
		try initial.write(to: moved, atomically: true, encoding: .utf8)
		try await reopened.linkCaptionSource(id, to: moved)
		try await checkReveal(reopened, id, moved)
		precondition(reopened.project.captionCue(id: first)?.text == "Alpha")
		let undo = UndoManager()
		undo.groupsByEvent = false
		reopened.installUndoManager(undo)
		undo.beginUndoGrouping()
		try reopened.deleteTrack(id: track.id)
		undo.endUndoGrouping()
		precondition(reopened.project.captionTrack == nil && reopened.project.captionSource(id)?.trackID == nil)
		undo.undo()
		precondition(reopened.project.captionSource(id)?.trackID == track.id)
		undo.redo()
		precondition(reopened.project.captionTrack == nil)
		undo.groupsByEvent = true
		reopened.activateCaptionSource(id)
		try await waitFor("reapply") { !reopened.isImporting }
		precondition(reopened.project.captionSources.count == 1 && reopened.project.captionTrack?.captionCues.count == 2)
		let retained = reopened.project.captionTrack!
		reopened.detachCaptionSource(id)
		let detachedWatch = monitor(reopened)
		try changed.write(to: moved, atomically: true, encoding: .utf8)
		try await waitFor("detached source") { reopened.project.captionSource(id)?.baseline.first?.text == "Apple" }
		precondition(reopened.project.captionTrack == retained)
		detachedWatch.cancel()
		await detachedWatch.value
		print("PASS reopen, relink, delete, undo, redo, reapply and detach")
	}
}
