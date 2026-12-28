import AppKit
import SwiftUI
import AVFoundation
@testable import Trimato

@MainActor private final class CaptionMenuSelection: ObservableObject {
	@Published var clip: StandaloneClipCommandContext?
}

private struct CaptionMenuHost: View {
	@ObservedObject var selection: CaptionMenuSelection
	var body: some View {
		TimelineCaptionMenu(standalone: selection.clip, trackEditor: nil,
			placementPlayer: nil, viewModel: nil, projectCommandController: nil)
	}
}

// Pass a new scratch directory and the directory holding the Festive Folding fixtures.
@main @MainActor struct ClipCaptionCheck {
	static func t(_ seconds: Double) -> ProjectTime { ProjectTime(seconds: seconds) }
	static func span(_ start: Double, _ end: Double) -> CMTimeRange {
		CMTimeRange(start: t(start).cmTime, end: t(end).cmTime)
	}
	static func checkBoard(_ player: VideoPlayerViewModel) async throws {
		let context = StandaloneClipCommandContext(viewModel: player)
		if #available(macOS 14.4, *) {
			let selection = CaptionMenuSelection()
			let menu = NSHostingMenu(rootView: CaptionMenuHost(selection: selection))
			for standalone in [false, true, false, true] {
				selection.clip = standalone ? context : nil
				try await Task.sleep(for: .milliseconds(50))
				menu.update()
				guard let captions = menu.item(withTitle: "Captions")?.submenu else {
					throw ExportProblem("Missing Captions submenu: \(menu.items)")
				}
				captions.update()
				let labels = captions.items.map(\.title)
				let expected = standalone ? ["Import Captions…", "Remove Captions", "Export Captions…"]
					: ["New Caption…", "Finalize Captions", "Export Captions…"]
				guard labels == expected else { throw ExportProblem("Wrong caption commands: \(labels)") }
				if standalone {
					guard captions.items[0].isEnabled else { throw ExportProblem("Import Captions disabled") }
					captions.performActionForItem(at: 0)
					guard player.captions.choosing else { throw ExportProblem("Import did not reach the clip") }
					player.captions.choosing = false
				}
			}
		}
		let effects = StandaloneClipEffects(asset: try await player.standaloneSourceRecord(), model: player)
		let title = ClipEditorMediaKind.name(hasVideo: player.hasVideo)
		let content = StandaloneBoardContent(viewModel: player, commandContext: context, editorName: title,
			preparing: false, needsRelink: false, effects: effects, effectsError: nil,
			announceClipReady: {}, relink: {}, captureEdits: {}, prepareEffects: {})
		let controller = NSHostingController(rootView: content.environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentViewController: controller)
		window.isReleasedWhenClosed = false
		defer { window.close() }
		func read(_ obj: NSObject, _ key: String) -> Any? {
			obj.responds(to: NSSelectorFromString(key)) ? obj.value(forKey: key) : nil
		}
		func tree(_ obj: NSObject) -> [NSObject] {
			[obj] + ((read(obj, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(tree)
		}
		for (size, width) in [(InterfaceTextSize.standard, 900), (.largest, 900), (.largest, 700),
			(.extraLarge, 900), (.large, 900), (.larger, 900), (.standard, 700), (.standard, 900)] {
			UserDefaults.standard.setVolatileDomain([AppPreferenceKey.interfaceTextSize: size.rawValue,
				AppPreferenceKey.timecodeFeedback: TimecodeFeedback.onDemand.rawValue], forName: UserDefaults.argumentDomain)
			try await Task.sleep(for: .milliseconds(100))
			window.setContentSize(NSSize(width: width, height: 600))
			for _ in 0..<5 {
				controller.view.layoutSubtreeIfNeeded()
				controller.view.display()
				try await Task.sleep(for: .milliseconds(40))
			}
			precondition(!window.isVisible && !window.isKeyWindow && !NSApp.isActive)
			let items = tree(window)
			let bounds = window.convertToScreen(window.contentLayoutRect)
			guard bounds.height <= 700, bounds.width <= 900 else {
				throw ExportProblem("Unexpected minimum board size at \(size): \(bounds.size)")
			}
			func index(_ label: String, _ role: String) throws -> Int {
				let matches = items.indices.filter {
					read(items[$0], "accessibilityLabel") as? String == label &&
						read(items[$0], "accessibilityRole") as? String == role
				}
				guard matches.count == 1 else { throw ExportProblem("Expected one \(label), found \(matches.count)") }
				return matches[0]
			}
			func frame(_ index: Int) throws -> NSRect {
				guard let rect = (read(items[index], "accessibilityFrame") as? NSValue)?.rectValue,
					!rect.isEmpty, bounds.insetBy(dx: -1, dy: -1).contains(rect) else {
					throw ExportProblem("Outside \(bounds): \(String(describing: read(items[index], "accessibilityLabel")))")
				}
				return rect
			}
			let toolbar = try index("Clip Navigation", "AXToolbar")
			let buttons = tree(items[toolbar]).dropFirst().compactMap { read($0, "accessibilityLabel") as? String }
			guard buttons == ["Go to start", "Previous timeline point", "Next timeline point", "Go to end"]
				else { throw ExportProblem("Navigation buttons: \(buttons)") }
			let heading = try index(title, "AXHeading")
			let slider = try index("Clip playhead", "AXSlider")
			let playback = try index("Playback", "AXGroup")
			let markers = try index("Markers", "AXGroup")
			let effects = try index("Clip Effects", "AXHeading")
			let add = try index("Add Effect…", "AXButton")
			let export = try index("Export Clip…", "AXButton")
			let create = try index("Create Project from Clip", "AXButton")
			let waveform = try index("Export Waveform Image…", "AXButton")
			let order = [heading, slider, playback, markers, effects, add, export, waveform, create]
			let frames = try order.map(frame)
			guard order == order.sorted(), frames.indices.allSatisfy({ i in
				frames.prefix(i).allSatisfy { !$0.intersects(frames[i]) }
			}) else { throw ExportProblem("Order or overlap: \(order) \(frames)") }
			if player.hasVideo {
				let image = try frame(index("Video frame", "AXImage"))
				guard image.height >= 96, image.minY >= frames[1].maxY, image.maxY <= frames[0].minY
					else { throw ExportProblem("Video preview layout: \(image)") }
			}
			print("PASS", title, size, bounds.size, "toolbar, order and bounds")
		}
	}

	static func checkProgressWindow(_ model: VideoPlayerViewModel) async throws {
		let context = StandaloneClipCommandContext(viewModel: model)
		context.configureCreateAction {}
		context.createProject()
		context.progressRequested = true
		var cancelled = 0
		context.cancelCreation = { cancelled += 1 }
		let host = NSHostingController(rootView: ClipProjectWindow(context: context).environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentViewController: host)
		window.title = "Creating Project"
		window.isReleasedWhenClosed = false
		defer { window.close() }
		host.view.layoutSubtreeIfNeeded()
		host.view.display()
		try await Task.sleep(for: .milliseconds(80))
		// Hidden NSWindows, including regular document windows, can return AXDialog.
		// The hosted scene test checks the subrole with the actual window visible.
		guard !window.isVisible, !NSApp.isActive, window.sheetParent == nil, NSApp.modalWindow == nil,
			window.accessibilityRole() == .window, !(window is NSPanel), window.styleMask.contains(.titled) else {
			throw ExportProblem("Unexpected progress window configuration")
		}
		func read(_ obj: NSObject, _ key: String) -> Any? {
			obj.responds(to: NSSelectorFromString(key)) ? obj.value(forKey: key) : nil
		}
		func tree(_ obj: NSObject) -> [NSObject] {
			[obj] + ((read(obj, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(tree)
		}
		let items = tree(host.view)
		let roles = items.compactMap { read($0, "accessibilityRole") as? String }
		guard roles.contains("AXProgressIndicator") || roles.contains("AXBusyIndicator"),
			let button = items.first(where: { read($0, "accessibilityRole") as? String == "AXButton" &&
				read($0, "accessibilityLabel") as? String == "Cancel" }) else {
			throw ExportProblem("Missing progress or Cancel: \(roles)")
		}
		let press = NSSelectorFromString("accessibilityPerformPress")
		guard button.responds(to: press) else { throw ExportProblem("Cancel cannot be pressed") }
		typealias Action = @convention(c) (AnyObject, Selector) -> Bool
		let action = unsafeBitCast(button.method(for: press), to: Action.self)
		precondition(action(button, press))
		try await Task.sleep(for: .milliseconds(40))
		guard cancelled == 1 else { throw ExportProblem("Cancel did not reach the originating board") }
		print("PASS hidden progress window, indicator, Cancel and no modal session")
	}

	static func checkTransfer(input: URL, model: VideoPlayerViewModel, project: TrimatoProject) throws {
		let destination = ProjectDocument(project: project, isExplicitlySaved: false)
		let duplicate = ProjectDocument(project: project, isExplicitlySaved: false)
		let source = ProjectDocument(clip: ExternalMediaOpenRequest(url: input))
		source.project.cuttingBoard?.inPoint = t(0.1)
		let native = NSDocument()
		let board = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
			styleMask: [.titled], backing: .buffered, defer: false)
		board.isReleasedWhenClosed = false
		native.addWindowController(NSWindowController(window: board))
		let documents = NSDocumentController.shared
		documents.addDocument(native)
		defer { if documents.documents.contains(native) { native.close() } }
		let saves = ProjectWindowSaveCoordinator(projectDocument: source)
		saves.attach(to: board)
		let context = StandaloneClipCommandContext(viewModel: model)
		context.saveCoordinator = saves
		func start() {
			context.beginTransfer(from: source.project.cuttingBoard)
			context.transfer(to: destination)
		}
		func verifyKept() {
			precondition(documents.document(for: board) === native && !saves.isConfirmingClose && !board.isVisible)
		}
		start()
		StandaloneClipCommandContext.workspacePrepared(duplicate, succeeded: true)
		verifyKept()
		StandaloneClipCommandContext.workspacePrepared(destination, succeeded: false)
		verifyKept()
		start()
		source.project.cuttingBoard?.inPoint = t(0.2)
		StandaloneClipCommandContext.workspacePrepared(destination, succeeded: true)
		verifyKept()
		native.fileURL = input.deletingLastPathComponent().appendingPathComponent("Saved.trimato")
		start()
		StandaloneClipCommandContext.workspacePrepared(destination, succeeded: true)
		verifyKept()
		native.fileURL = nil
		start()
		StandaloneClipCommandContext.workspacePrepared(destination, succeeded: true)
		precondition(!documents.documents.contains(native) && !saves.isConfirmingClose)
		precondition(destination.hasUnsavedChanges && destination.project == project)
		print("PASS transfer closes only matching unchanged untitled board after workspace success")
	}

	static func checkCaptioner(asset: MediaAssetRecord, input: URL) async throws {
		var project = TrimatoProject()
		project.media = [asset]
		let ranges = [SourceSegment(sourceRange: ProjectTimeRange(span(0,3)))]
		let ids = try (0..<3).map { _ in try project.append(asset: asset, segments: ranges) }
		let voice = TimelineClip(assetID: asset.id, name: "Introduction", segments: ranges, timelineStart: t(3))
		project.tracks.append(TimelineTrack(name: "Voicer", kind: .audio, clips: [voice]))
		let controller = ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _,_,_ in })
		let player = ProjectPlayerViewModel(announcementHandler: { _ in })
		player.player.isMuted = true
		controller.installProjectPlayer(player)
		player.prepare(project: project, mediaURLs: [asset.id: input])
		defer { player.cancelPreparation() }
		for _ in 0..<2000 where !player.canControlPlayback { try await Task.sleep(for: .milliseconds(5)) }
		let pane = CaptionEditorWindowCoordinator(controller: controller)
		func seek(_ time: Double) async throws {
			let ok = await withCheckedContinuation { continuation in
				player.jump(to: time) { continuation.resume(returning: $0) }
			}
			guard ok else { throw ExportProblem("Captioner could not seek to \(time)") }
		}
		for i in 0..<3 {
			try await seek(Double(i * 3) + 0.5)
			player.markIn()
			try await seek(Double(i * 3) + 2.5)
			player.markOut()
			pane.openNew()
			guard let session = pane.activeSession, session.connection == [ids[i]] else {
				throw ExportProblem("Unexpected initial Captioner connection at \(i)")
			}
			session.text = "Part \(i)"
			if i == 1 {
				guard session.options.contains(where: { $0.label == "Voicer, Introduction" }) else {
					throw ExportProblem("Missing alternate clip")
				}
				try await checkCaptionPicker(session)
			}
			session.save()
			guard session.errorMessage == nil, pane.activeSession == nil else { throw ExportProblem("Captioner save failed") }
		}
		let middle = controller.project.captionTrack!.sortedCaptionCues[1]
		pane.open(cue: middle)
		let draft = pane.activeSession!
		draft.connection = [voice.id]
		precondition(draft.hasPendingQuitEdits)
		draft.cancel()
		precondition(controller.project.captionConnections[middle.id] == [ids[1]])
		pane.open(cue: middle)
		pane.activeSession!.connection = [voice.id]
		pane.activeSession!.save()
		pane.open(cue: middle)
		precondition(pane.activeSession!.connection == [voice.id])
		pane.activeSession!.start = .init(t(6.5))
		pane.activeSession!.end = .init(t(8.5))
		precondition(pane.activeSession!.connection == [ids[2]])
		pane.activeSession!.cancel()
		controller.finalizeCaptions()
		let saved = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(controller.project))
		let cues = saved.captionTrack!.sortedCaptionCues
		guard cues.count == 3, cues.allSatisfy({ !$0.isDraft }), saved.captionConnections[middle.id] == [voice.id] else {
			throw ExportProblem("Finalization lost the selected connection")
		}
		let reopened = ProjectController(document: ProjectDocument(project: saved), postAccessibilityNotification: { _,_,_ in })
		let undo = UndoManager()
		undo.groupsByEvent = false
		reopened.installUndoManager(undo)
		func remove(_ id: UUID) {
			undo.beginUndoGrouping()
			reopened.deleteTimelineClip(id: id, selecting: .project)
			undo.endUndoGrouping()
		}
		remove(voice.id)
		precondition(reopened.project.captionCue(id: middle.id) == nil)
		undo.undo()
		precondition(reopened.project.captionConnections[middle.id] == [voice.id])
		remove(ids[1])
		precondition(reopened.project.captionCue(id: middle.id) == cues[1])
		precondition(reopened.project.captionCue(id: cues[2].id)?.start == cues[2].start - t(3))
		undo.undo()
		undo.beginUndoGrouping()
		try reopened.updateCaptionCue(cues[1], connectedTo: [ids[1]])
		undo.endUndoGrouping()
		remove(ids[1])
		let remaining = reopened.project.captionTrack!.sortedCaptionCues
		precondition(remaining.count == 2 && remaining[0] == cues[0] && remaining[1].start == cues[2].start - t(3))
		undo.undo()
		precondition(reopened.project.captionTrack?.sortedCaptionCues == cues)
		undo.redo()
		precondition(reopened.project.captionTrack?.sortedCaptionCues == remaining)
		print("PASS Captioner creation, reconnect, cancel, finalize, reopen, timeline deletion, ripple, Undo and Redo", input.lastPathComponent)
	}

	static func checkCaptionPicker(_ session: CaptionEditorWindowSession) async throws {
		let root = CaptionEditorView(session: session, focusRevision: 0, cancel: {}).environment(\.accessibilityEnabled, true)
		let host = NSHostingView(rootView: root)
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = host
		defer { window.close() }
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(250))
		func read(_ obj: NSObject, _ key: String) -> Any? {
			obj.responds(to: NSSelectorFromString(key)) ? obj.value(forKey: key) : nil
		}
		func tree(_ obj: NSObject) -> [NSObject] {
			[obj] + ((read(obj, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(tree)
		}
		let items = tree(host)
		let roles = items.map { read($0, "accessibilityRole") as? String ?? "" }
		guard let popup = roles.firstIndex(of: "AXPopUpButton"), let out = roles.lastIndex(of: "AXTextField"),
			let text = roles.firstIndex(of: "AXTextArea"), out < popup, popup < text,
			!window.isVisible, !NSApp.isActive else { throw ExportProblem("Captioner order \(roles)") }
		let label = read(items[popup], "accessibilityLabel") as? String
		let title = read(items[popup], "accessibilityTitleUIElement") as? NSObject
		guard label == "Connected Clip" || title.flatMap({ read($0, "accessibilityValue") as? String }) == "Connected Clip" else {
			throw ExportProblem("Missing Connected Clip label")
		}
		guard let value = read(items[popup], "accessibilityValue") as? String, value == session.options.first?.label,
			host.fittingSize.width <= 441 else { throw ExportProblem("Unexpected Captioner value or width") }
		print("PASS Captioner native picker label and order", value)
	}

	static func checkCreation(input: URL, guide: URL, audio: Bool) async throws {
		let model = VideoPlayerViewModel(announcementHandler: { _ in })
		model.player.isMuted = true
		defer { model.closeMedia() }
		do {
			_ = try await model.makeProjectFromCurrentClip()
			throw ExportProblem("Created a project without media")
		} catch StandaloneProjectCreationError.clipNotReady {}
		model.load(url: input, initialInMarker: t(0.5), initialOutMarker: t(1.5), initialPosition: t(1.25),
			initialStandaloneMix: audio ? .neutral : nil)
		for _ in 0..<2000 where model.isLoadingMedia { try await Task.sleep(for: .milliseconds(5)) }
		guard model.hasMedia, abs(model.currentTime - 1.25) < 0.001,
			abs(model.player.currentTime().seconds - 1.25) < 0.001 else { throw ExportProblem("Incorrect opening position") }
		print("PASS exact initial seek", audio ? "audio" : "video")
		let task = Task { @MainActor in try await model.makeProjectFromCurrentClip() }
		task.cancel()
		do {
			_ = try await task.value
			throw ExportProblem("Cancelled creation returned a project")
		} catch is CancellationError {}
		try await checkProgressWindow(model)
		let plain = try await model.makeProjectFromCurrentClip()
		precondition(plain.captionTrack == nil)
		try await checkCaptioner(asset: plain.media[0], input: input)
		await model.captions.load(guide)
		let effect = ClipFilter(kind: audio ? .tone : .brightnessContrast)
		let marked = try await model.makeProjectFromCurrentClip(filters: [effect])
		guard let selected = marked.captionTrack?.sortedCaptionCues else { throw ExportProblem("Missing marked captions") }
		precondition(selected.map(\.start) == [.zero, t(0.5)] && selected.map(\.end) == [t(0.4),t(1)])
		model.deleteSelection()
		for _ in 0..<2000 where model.isApplyingEdit { try await Task.sleep(for: .milliseconds(5)) }
		let edited = try await model.makeProjectFromCurrentClip(filters: [effect])
		let reopened = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(edited))
		guard let cues = reopened.captionTrack?.sortedCaptionCues else { throw ExportProblem("Missing edited captions") }
		precondition(cues.map(\.text) == ["Beginning","Second passage"])
		precondition(cues.map(\.start) == [.zero,t(0.5)] && cues.map(\.end) == [t(0.5),t(1)])
		precondition(reopened.tracks.flatMap(\.clips).contains { $0.filters == [effect] })
		try checkTransfer(input: input, model: model, project: edited)
		let context = StandaloneClipCommandContext(viewModel: model)
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
			styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		defer { window.close() }
		var presented = [UUID]()
		let host = NSHostingView(rootView: Text("Clip").modifier(ClipProjectProgress(context: context,
			cancel: {}, present: { presented.append($0.id) })))
		window.contentView = host
		for result in [StandaloneClipCommandContext.Creation.cancelled, .failed("Test failure"), .ready(edited), .ready(marked)] {
			let before = presented
			context.configureCreateAction { [weak context] in context?.finishCreatingProject(result) }
			context.createProject()
			context.createProject()
			for _ in 0..<100 where context.isCreatingProject {
				host.layoutSubtreeIfNeeded()
				host.display()
				try await Task.sleep(for: .milliseconds(5))
			}
			guard !context.isCreatingProject, !window.isVisible, !NSApp.isActive else {
				throw ExportProblem("Fast project handoff failed")
			}
			if case .ready(let project) = result { precondition(presented == before + [project.id]) }
			else { precondition(presented == before) }
			if case .failed(let message) = result { precondition(context.creationError == message) }
			else { precondition(context.creationError == nil) }
			context.creationError = nil
			precondition(context.takeCreatedProject() == nil)
		}
		for project in [marked, reopened] {
			let entry = project.primaryTimeline[0]
			let opening = try ClipEditorOpeningConfiguration.make(segments: entry.segments, sourceDuration: t(3))
			let controller = ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _,_,_ in })
			controller.timelinePlayhead = project.captionTrack!.sortedCaptionCues[1].start
			let board = ClipPlacementCommandContext(controller: controller, editSelection: .timelineClip(entry.id), segments: entry.segments)
			controller.timelinePlayhead = .zero
			let position = opening.position(in: board.editedClip!, at: board.openingTime)
			model.load(url: input, sourceSegments: opening.playbackSegments, initialInMarker: opening.inMarker,
				initialOutMarker: opening.outMarker, initialPosition: position, audioOnly: audio)
			for _ in 0..<2000 where model.isLoadingMedia { try await Task.sleep(for: .milliseconds(5)) }
			guard model.hasMedia, abs(model.player.currentTime().seconds - position.seconds) < 0.001 else {
				throw ExportProblem("Caption seek failed when reopening \(input.lastPathComponent)")
			}
			model.captions.useProjectCaptions(project.cuttingBoardCaptions(for: board.editedClip!))
			let inherited = model.visibleCaptions
			precondition(inherited.count == 2 && inherited[1].start == position)
			await model.captions.load(guide)
			precondition(model.captions.hasFile)
			model.captions.remove()
			precondition(model.visibleCaptions == inherited)
			model.closeMedia()
			precondition(model.visibleCaptions.isEmpty)
		}
		print("PASS reopened single and multiple ranges, caption position, override, restore, close", input.lastPathComponent)
		print("PASS project creation, selection, deletion, effects, reopen, immediate handoff, cancellation, failure, retry",input.lastPathComponent)
	}

	static func checkConnections(source: MediaAssetRecord, input: [CaptionCue], file: URL,
		edited: ClipEditTimeline, after: [CaptionCue]) throws {
		let full = [SourceSegment(sourceRange: .init(start: .zero, duration: source.duration))]
		let original = try StandaloneClipProjectBuilder.build(asset: source, timelineSegments: full, captions: input)
		let controller = ProjectController(document: ProjectDocument(project: original), postAccessibilityNotification: { _,_,_ in })
		let undo = UndoManager()
		undo.groupsByEvent = false
		controller.installUndoManager(undo)
		let id = original.primaryTimeline[0].id
		let segments = edited.sourceRanges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
		undo.beginUndoGrouping()
		try controller.updateClipDraft(.timelineClip(id), segments: segments, audio: nil, filters: [])
		undo.endUndoGrouping()
		let cut = controller.project
		let live = cut.captionTrack?.sortedCaptionCues ?? []
		guard live.map(\.text) == after.map(\.text), live.map(\.start) == after.map(\.start),
			live.map(\.end) == after.map(\.end) else { throw ExportProblem("Project cut differs from standalone cut \(live.count) vs \(after.count)") }
		undo.undo()
		precondition(controller.project.captionTrack == original.captionTrack)
		undo.redo()
		precondition(controller.project.captionTrack == cut.captionTrack)
		let reopened = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(cut))
		precondition(reopened.captionConnections == cut.captionConnections && !cut.captionConnections.isEmpty)
		let clip = reopened.timelineClip(id: id)!
		let board = ClipCaptionSession()
		board.update(edited.sourceRanges)
		board.useProjectCaptions(reopened.cuttingBoardCaptions(for: clip))
		precondition(!board.hasFile && board.cues == live)
		let opening = try ClipEditorOpeningConfiguration.make(segments: segments, sourceDuration: source.duration)
		precondition(opening.position(in: clip, at: live[1].start) == live[1].start)
		let track = cut.tracks.first { $0.role == .primaryVideo }!
		let session = TrackEffectsSession(controller: controller, track: track)
		let preview = try session.previewProject()
		precondition(session.previewCaptions(in: preview) == live)
		print("PASS project trim, undo, redo, reopen and inherited cues", live.count)
		var short = TrimatoProject(name: "Connections")
		short.media = [source]
		let excerpt = [SourceSegment(sourceRange: ProjectTimeRange(span(30,40)))]
		let first = try short.append(asset: source, segments: excerpt)
		let second = try short.append(asset: source, segments: excerpt)
		var layered = short
		let narration = TimelineClip(assetID: source.id, name: "Narration", segments: excerpt)
		layered.tracks.append(.init(name: "Voicer", kind: .audio, clips: [narration]))
		let author = ProjectController(document: ProjectDocument(project: layered), postAccessibilityNotification: { _,_,_ in })
		let passage = try author.addCaptionCue(start: t(1), end: t(9), text: "The first sentence. The second sentence.", connectedTo: [narration.id])
		author.finalizeCaptions()
		let parts = author.project.captionTrack!.sortedCaptionCues
		guard parts.count >= 2, parts.first?.id == passage,
			parts.allSatisfy({ author.project.captionConnections[$0.id] == [narration.id] }) else {
			throw ExportProblem("Finalized passage lost its narration connection")
		}
		author.deleteTimelineClip(id: narration.id, selecting: .project)
		precondition(author.project.captionTrack?.captionCues.isEmpty == true)
		let across = try author.addCaptionCue(start: t(9), end: t(12), text: "Across the cut")
		precondition(author.project.captionConnections[across] == [first, second])
		author.deleteTimelineClip(id: first, selecting: .project)
		precondition(author.project.captionCue(id: across)?.start == .zero && author.project.captionCue(id: across)?.end == t(2))
		print("PASS Captioner split passage follows narration and cross-cut caption follows surviving clip")
		let cue = CaptionCue(start: t(12), end: t(16), text: "Only on the second clip")
		try short.addCaptionCues([cue])
		let secondClip = short.timelineClip(id: second)!
		let single = try ClipEditorOpeningConfiguration.make(segments: excerpt, sourceDuration: source.duration)
		precondition(single.position(in: secondClip, at: t(12)) == t(32))
		precondition(short.cuttingBoardCaptions(for: secondClip).first?.start == t(32))
		precondition(short.cuttingBoardCaptions(for: short.timelineClip(id: first)!).isEmpty)
		let selected = TrackEffectsSession(controller: ProjectController(document: ProjectDocument(project: short),
			postAccessibilityNotification: { _,_,_ in }), track: short.tracks.first { $0.role == .primaryVideo }!, selectedIDs: [second])
		let packed = try selected.previewProject()
		precondition(selected.previewTime(t(12), in: packed) == t(2) && selected.previewCaptions(in: packed).first?.start == t(2))
		var reordered = short
		try reordered.moveTrackClip(id: second, to: 0)
		reordered.followCaptionEdits(from: short)
		precondition(reordered.captionTrack?.captionCues.first?.start == t(2))
		var manual = reordered
		try manual.moveCaptions([cue.id], to: t(11))
		manual.followCaptionEdits(from: reordered)
		var rebased = manual
		try rebased.removeTrackClip(id: second)
		rebased.followCaptionEdits(from: manual)
		precondition(rebased.captionTrack?.captionCues.first?.start == t(1))
		let audioTrack = short.tracks.first { $0.role == .primaryAudio }!
		let analysis = TrackSilenceAnalysis(project: short, trackID: audioTrack.id, pauses: [ProjectTimeRange(span(13,15))])
		for scope in TrackSilenceRippleScope.allCases {
			let trimmed = try analysis.edit(including: [0], scope: scope)
			precondition(trimmed.project.captionTrack?.captionCues.first?.end == t(14))
		}
		var inserted = short
		_ = try inserted.insert(asset: source, segments: excerpt, at: t(14))
		inserted.followCaptionEdits(from: short)
		precondition(inserted.captionTrack?.sortedCaptionCues.map(\.start) == [t(12), t(24)])
		var frozen = short
		let request = FreezeFrameRequest(trackID: short.tracks.first { $0.role == .primaryVideo }!.id,
			clip: secondClip, time: t(14))
		let image = MediaAssetRecord(name: "Hold", originalPath: "", duration: t(3), naturalWidth: 640,
			naturalHeight: 360, hasAudio: false, sourceEdit: [.init(sourceRange: .init(span(0,3)))], image: ImageAppearance())
		_ = try frozen.insertFreezeFrame(image, at: request)
		frozen.followCaptionEdits(from: short)
		precondition(frozen.captionTrack?.sortedCaptionCues.map(\.start) == [t(12),t(17)])
		precondition(frozen.captionTrack?.sortedCaptionCues.map(\.end) == [t(14),t(19)])
		var audio = source
		audio.naturalWidth = nil
		audio.naturalHeight = nil
		let speech = try StandaloneClipProjectBuilder.build(asset: audio, timelineSegments: full, captions: [cue])
		var excerpted = speech
		let sound = speech.tracks.first { $0.role == .primaryAudio }!.clips[0]
		try excerpted.updateTrackClip(id: sound.id, segments: [.init(sourceRange: .init(span(10, 20)))])
		excerpted.followCaptionEdits(from: speech)
		precondition(excerpted.captionTrack?.captionCues.first?.start == t(2))
		print("PASS move, manual retiming, both silence scopes, freeze frame, audio-only")
		var split = short
		_ = try split.splitClip(id: second, atTimelineTime: t(14))
		split.followCaptionEdits(from: short)
		precondition(split.captionTrack?.captionCues == [cue] && split.captionConnections[cue.id]?.count == 2)
		var moved = split
		try moved.removeTrackClip(id: first)
		moved.followCaptionEdits(from: split)
		precondition(moved.captionTrack?.captionCues.first?.start == t(2))
		var link = CaptionSource(url: file, folder: nil, cues: [cue])
		link.trackID = moved.captionTrack?.id
		moved.captionSources = [link]
		var correction = cue
		correction.text = "Corrected"
		moved.syncCaptions([correction], from: link.id)
		precondition(moved.captionTrack?.captionCues.first?.start == t(2) && moved.captionTrack?.captionCues.first?.text == correction.text)
		var copied = short
		let copy = try copied.duplicateTrackClip(id: second, after: second)
		copied.followCaptionEdits(from: short)
		precondition(copied.captionTrack?.sortedCaptionCues.map(\.start) == [t(12), t(22)])
		var deleted = copied
		try deleted.removeTrackClip(id: copy)
		deleted.followCaptionEdits(from: copied)
		precondition(deleted.captionTrack?.captionCues == [cue])
		print("PASS source offsets, selected clips, split, ripple, external correction, duplicate and delete")
	}

	static func main() async throws {
		NSApplication.shared.setActivationPolicy(.prohibited)
		NSApplication.shared.finishLaunching()
		setbuf(stdout, nil)
		let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
		let assets = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
		let movie = assets.appendingPathComponent("Festive Folding Trimmed.mp4")
		let length = try await AVURLAsset(url: movie).load(.duration)
		let timeline = ClipEditTimeline(sourceDuration: length)
		var edited = timeline
		try edited.delete(editedRange: span(2, 19))
		for format in CaptionFileFormat.allCases {
			let file = movie.deletingPathExtension().appendingPathExtension(format.fileExtension)
			let original = try Data(contentsOf: file)
			let input = try CaptionFileCodec.decode(data: original, format: format)
			let captions = ClipCaptionSession()
			captions.limit = ProjectTime(length)
			captions.update(timeline.sourceRanges)
			await captions.load(file)
			guard captions.failure == nil else { throw ExportProblem(captions.failure!.message) }
			precondition(captions.cues.count == input.count)
			var requests = [String]()
			captions.deliverImport(ready: false) { requests.append($0) }
			precondition(requests.isEmpty)
			for _ in 0..<2 { captions.deliverImport(ready: true) { requests.append($0) } }
			precondition(requests == ["\(input.count.formatted()) captions imported"])
			await captions.load(file)
			captions.clearImportFeedback()
			captions.deliverImport(ready: true) { requests.append($0) }
			precondition(requests.count == 1)
			captions.update(edited.sourceRanges)
			let after = captions.cues
			precondition(after[0].end == t(2) && after[1].start == t(2))
			let point = VideoPlayerViewModel.timelineDestination(from: .zero, movingForward: true, duration: edited.duration,
				inMarker: nil, outMarker: nil, sourceRanges: edited.sourceRanges, captions: after)
			precondition(point?.caption == after[1].text && point?.editNumber == 1)
			captions.update(timeline.sourceRanges)
			precondition(captions.cues.map(\.start) == input.map(\.start))
			captions.update(edited.sourceRanges)
			precondition(captions.cues == after)
			let selected = CaptionFileCodec.cues(after, within: ProjectTimeRange(span(1,4)))
			precondition(selected.first?.start == .zero && selected[0].end == t(1))
			let session = ExporterSession(.clip, origin: nil, name: "Sample", urls: [:],
				formats: [.original, .compactMP4, .m4a], clipCaptions: selected)
			session.clip = { _,_ in }
			precondition(!session.canBurn && session.model.captionDelivery != .burnedIn)
			session.model.includeCaptions = true
			session.kind = .audio
			session.model.captionDelivery = format == .subRip ? .subRip : .webVTT
			let jobs = try session.jobs()
			precondition(jobs.count == 2 && !session.canBurn)
			let sidecar = root.appendingPathComponent(jobs[1].name)
			try await jobs[1].render(sidecar) { _ in }
			let saved = try CaptionFileCodec.decode(data: Data(contentsOf: sidecar), format: format)
			precondition(saved.map(\.text) == selected.map(\.text) && saved.map(\.start) == selected.map(\.start))
			let source = MediaAssetRecord(name: "Workshop", originalPath: movie.path, duration: ProjectTime(length),
				naturalWidth: 640, naturalHeight: 360, frameRate: 25, hasAudio: true, sourceEdit: [], playbackMode: .nativePassthrough)
			try checkConnections(source: source, input: input, file: file, edited: edited, after: after)
			let segments = edited.sourceRanges(in: span(1,4)).map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
			let created = try StandaloneClipProjectBuilder.build(asset: source, timelineSegments: segments,
				captions: captions.projectCues(segments))
			let createdCues = created.captionTrack?.sortedCaptionCues ?? []
			precondition(createdCues.map(\.text) == selected.map(\.text))
			precondition(createdCues.map(\.start) == selected.map(\.start) && createdCues.map(\.end) == selected.map(\.end))
			var project = TrimatoProject(name: "Placement")
			project.media = [source]
			_ = try project.append(asset: source, segments: [SourceSegment(sourceRange: ProjectTimeRange(span(0,5)))])
			let controller = ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _,_,_ in })
			let undo = UndoManager()
			undo.groupsByEvent = false
			controller.installUndoManager(undo)
			let board = ClipPlacementCommandContext(controller: controller, editSelection: .asset(source.id), segments: segments)
			board.captionSession = captions
			precondition(captions.appendedCues(segments).isEmpty)
			captions.includeOnAppend = true
			undo.beginUndoGrouping()
			let clip = board.place(.append, onTrack: nil)
			undo.endUndoGrouping()
			guard let clip, let added = controller.project.captionTrack?.sortedCaptionCues else { throw ExportProblem("Append failed") }
			precondition(controller.project.startTime(of: clip) == t(5))
			precondition(added.map(\.text) == selected.map(\.text) && added.map(\.start) == selected.map { $0.start + t(5) })
			undo.undo()
			precondition(controller.project.timelineClip(id: clip) == nil && controller.project.captionTrack == nil)
			undo.redo()
			precondition(controller.project.timelineClip(id: clip) != nil && controller.project.captionTrack?.sortedCaptionCues == added)
			undo.beginUndoGrouping()
			let other = board.createTrackAndPlace(.append, kind: .audio, name: "Workshop sound")
			undo.endUndoGrouping()
			guard let other, let all = controller.project.captionTrack?.captionCues else { throw ExportProblem("Track append failed") }
			precondition(all.count == added.count * 2 && Set(all.map(\.id)).count == all.count)
			precondition(controller.project.startTime(of: other) == .zero)
			undo.undo()
			precondition(controller.project.captionTrack?.sortedCaptionCues == added)
			print("PASS placement, new audio track, Undo and Redo")
			let trackSession = ClipCaptionSession()
			let full = TimelineClip(assetID: source.id, name: "Whole", segments: [SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(length)))])
			let shorter = TimelineClip(assetID: source.id, name: "Shorter", segments: edited.sourceRanges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) })
			trackSession.prepareBoard([full], duration: full.duration)
			await trackSession.load(file)
			trackSession.trim(SilenceTimeMap([ProjectTimeRange(span(2,19))]))
			trackSession.prepareBoard([shorter], duration: shorter.duration)
			precondition(trackSession.cues.map(\.start) == after.map(\.start))
			trackSession.prepareBoard([full], duration: full.duration)
			precondition(trackSession.cues.map(\.start) == input.map(\.start))
			trackSession.prepareBoard([shorter], duration: shorter.duration)
			precondition(trackSession.cues.map(\.start) == after.map(\.start))
			let player = ProjectPlayerViewModel(announcementHandler: { _ in })
			player.setPreviewEditPoints([.init(time: t(2), hasVideo: false, hasAudio: true, clipName: "Audio")])
			player.setBoardCaptions(trackSession.cues)
			precondition(player.editPoints.first { $0.time == t(2) }?.captionText == after[1].text)
			player.setBoardCaptions([])
			precondition(player.editPoints.count == 1 && player.editPoints[0].clipName == "Audio")
			print("PASS track edits, restore, repeat, and coincident navigation points")
			let invalid = root.appendingPathComponent("invalid." + format.fileExtension)
			try Data("Invalid".utf8).write(to: invalid)
			await captions.load(file)
			let replacement = captions.cues
			precondition(replacement.map(\.text) == after.map(\.text))
			await captions.load(invalid)
			captions.deliverImport(ready: true) { requests.append($0) }
			precondition(requests.count == 1)
			precondition(captions.failure != nil && captions.cues == replacement)
			captions.remove()
			precondition(!captions.hasFile && captions.cues.isEmpty)
			let unchanged = try Data(contentsOf: file)
			precondition(original == unchanged)
			print("PASS", format, input.count, "captions, cut, navigation, restore, repeat, selection, sidecar, failed replacement, removal")
		}
		let guide = root.appendingPathComponent("Guide.vtt")
		try Data("WEBVTT\n\n00:00.000 --> 00:00.900\nBeginning\n\n00:01.000 --> 00:02.000\nSecond passage\n".utf8).write(to: guide)
		UserDefaults.standard.setVolatileDomain([AppPreferenceKey.timecodeFeedback: TimecodeFeedback.onDemand.rawValue],
			forName: UserDefaults.argumentDomain)
		for audioOnly in [true,false] {
			let input = root.appendingPathComponent(audioOnly ? "Sound.wav" : "Picture.mov")
			let args = audioOnly ? ["sine=frequency=440:duration=3","-c:a","pcm_s16le"] :
				["testsrc2=size=320x180:rate=30:duration=3","-f","lavfi","-i","sine=frequency=440:duration=3",
				 "-c:v","prores_ks","-c:a","pcm_s16le"]
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i"] + args + [input.path])
			try await checkCreation(input: input, guide: guide, audio: audioOnly)
			var spoken = [String]()
			let player = VideoPlayerViewModel(announcementHandler: { spoken.append($0) })
			player.player.isMuted = true
			player.scopeKeyboardCommands { true }
			player.load(url: input, initialStandaloneMix: audioOnly ? .neutral : nil)
			for _ in 0..<2000 where player.isLoadingMedia { try await Task.sleep(for: .milliseconds(5)) }
			guard player.hasMedia else { throw ExportProblem("Could not load the clip") }
			await player.captions.load(guide)
			precondition(player.visibleCaptions.count == 2)
			for (key,label) in [(124,"Second passage"),(123,"Beginning")] {
				spoken.removeAll()
				let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
					windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key))!
				precondition(player.handleKeyEvent(event) == nil)
				for _ in 0..<500 where spoken.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
				guard spoken.count == 1, spoken[0].contains(label), !spoken[0].contains("seconds") else {
					throw ExportProblem("Navigation failed: \(spoken)")
				}
			}
			if audioOnly {
				let range = span(0.5,2)
				let selected = CaptionFileCodec.cues(player.visibleCaptions, within: ProjectTimeRange(range))
				let session = ExporterSession(.clip, origin: nil, name: "Spoken", urls: [:], formats: [.m4a], clipCaptions: selected)
				session.model.includeCaptions = true
				session.clip = { selection, progress in
					try await ClipExporter.export(asset: AVURLAsset(url: input), sourceRanges: [range], sourceContentType: nil,
						format: selection.format, to: selection.url, preserveSpatialAudio: false, progress: progress)
				}
				let jobs = try session.jobs()
				precondition(jobs.count == 2)
				for job in jobs { try await job.render(root.appendingPathComponent(job.name)) { _ in } }
				let info = try await FFmpegMediaProbe.inspect(url:root.appendingPathComponent(jobs[0].name))
				let data = try Data(contentsOf:root.appendingPathComponent(jobs[1].name))
				let saved = try CaptionFileCodec.decode(data:data, format:.webVTT)
				precondition(info.hasAudio && info.videoStream == nil)
				let file = try AVAudioFile(forReading: root.appendingPathComponent(jobs[0].name))
				let rate = file.processingFormat.sampleRate
				let decoded = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate * 2))!
				try file.read(into: decoded)
				guard Double(decoded.frameLength) == rate * 1.5 else {
					throw ExportProblem("Decoded \(decoded.frameLength) frames at \(rate) Hz for a 1.5 second selection.")
				}
				precondition(saved.first?.start == .zero && saved.last?.end == t(1.5))
				print("PASS M4A and WebVTT marked range")
			}
			try await checkBoard(player)
			player.closeMedia()
			precondition(player.visibleCaptions.isEmpty)
			print("PASS clip loading, Command+Right and Command+Left announcement requests, closing",input.lastPathComponent)
		}
		let spanning = CaptionCue(start:t(1),end:t(7),text:"One")
		let lost = CaptionCue(start:t(3),end:t(4),text:"Two")
		let cues = ClipCaptionMap(source:[spanning,lost]).project([span(0,2),span(5,8)])
		precondition(cues.count == 1 && cues[0].start == t(1) && cues[0].end == t(4))
		let ranges = [span(0,1.5),span(5,6.5)]
		let labels = [CaptionCue(start:t(0.5),end:t(2.5),text:"Across a cut")]
		for format in [ExportFormat.h264MP4,.compactMP4] {
			let file = root.appendingPathComponent(format.rawValue + ".mp4")
			let session = ExporterSession(.clip, origin: nil, name: "Sample", urls: [:], formats: [format], clipCaptions: labels)
			session.model.includeCaptions = true
			session.clip = { selection, progress in
				precondition(selection.captionDelivery == .burnedIn)
				try await ClipExporter.burnCaptions(labels, source: movie, ranges: ranges, selection: selection, progress: progress)
			}
			let jobs = try session.jobs()
			precondition(jobs.count == 1)
			try await jobs[0].render(file) { _ in }
			let result = try await FFmpegMediaProbe.inspect(url:file)
			guard let end = result.videoStream?.endSeconds, abs(end - 3) < 0.006, result.hasAudio else {
				throw ExportProblem("Wrong stream duration in \(file.lastPathComponent)")
			}
			print("PASS",format,end)
		}
		precondition(!NSApp.isActive && !NSApp.windows.contains(where: \.isVisible))
	}
}
