import SwiftUI
import Combine
import Accessibility
import AVFoundation
import UniformTypeIdentifiers

// Keep the source clock intact. A cut or an Undo only changes which parts are visible.
nonisolated struct ClipCaptionMap: Sendable {
	let source: [CaptionCue]

	func project(_ ranges: [CMTimeRange], joinFragments: Bool = false) -> [CaptionCue] {
		var result = [CaptionCue]()
		var last = [UUID: Int]()
		var offset = ProjectTime.zero
		let sorted = source.sorted { $0.start < $1.start }
		var first = 0
		var previous = ProjectTime.zero
		for raw in ranges {
			let range = ProjectTimeRange(raw)
			guard range.isValid else { continue }
			if range.start < previous { first = 0 }
			previous = range.start
			while first < sorted.count && sorted[first].end <= range.start { first += 1 }
			for cue in sorted[first...] {
				if cue.start >= range.end { break }
				let start = max(range.start, cue.start)
				let end = min(range.end, cue.end)
				guard start < end else { continue }
				var item = cue
				item.start = offset + (start - range.start)
				item.end = offset + (end - range.start)
				if let i = last[cue.id] {
					if result[i].end == item.start && (joinFragments || start > cue.start) {
						result[i].end = item.end
						continue
					}
					item.id = UUID()
				}
				last[cue.id] = result.count
				result.append(item)
			}
			offset = offset + range.duration
		}
		return result
	}
}

@MainActor
final class ClipCaptionSession: ObservableObject {
	@Published var choosing = false
	@Published private(set) var pendingImport: String?

	func clearImportFeedback() { pendingImport = nil }

	func deliverImport(ready: Bool, announce: (String) -> Void) {
		guard ready, !reading, !choosing, let message = pendingImport else { return }
		pendingImport = nil
		announce(message)
	}
	@Published var failure: ApplicationMessageDescriptor?
	@Published private(set) var reading = false
	@Published private(set) var cues: [CaptionCue] = []
	@Published var includeOnAppend = false
	private(set) var file: URL?
	private var map = ClipCaptionMap(source: [])
	private var inherited: [CaptionCue] = []
	private var boardClock = false

	func useProjectCaptions(_ cues: [CaptionCue], boardClock: Bool = false) {
		guard inherited != cues || self.boardClock != boardClock else { return }
		inherited = cues
		self.boardClock = boardClock
		if !hasFile { refresh() }
	}
	private var ranges: [CMTimeRange] = []
	private struct Part: Hashable {
		let asset: UUID
		let start: ProjectTime
		let ranges: [ProjectTimeRange]
	}
	private var layouts = [[Part]: [CMTimeRange]]()
	private var pendingTrim = false

	func prepareBoard(_ clips: [TimelineClip], duration: ProjectTime) {
		let layout = clips.map { Part(asset: $0.assetID, start: $0.timelineStart, ranges: $0.visibleSegments.map(\.sourceRange)) }
		if pendingTrim {
			pendingTrim = false
		} else if let saved = layouts[layout] {
			if ranges != saved { update(saved) }
		} else {
			limit = duration
			update([CMTimeRange(start: .zero, duration: duration.cmTime)])
		}
		layouts[layout] = ranges
	}

	// The synchronized player layer handles exact timing. Limit the amount
	// of artwork created at once for long transcripts.
	nonisolated static func preview(_ cues: [CaptionCue], second: Int) -> [CaptionCue] {
		let start = ProjectTime(seconds: Double(second - 1))
		let end = ProjectTime(seconds: Double(second + 2))
		return cues.filter { $0.start < end && $0.end > start }
	}

	nonisolated static func previewSize(_ size: CGSize?) -> CGSize? {
		guard let size, size.width > 0, size.height > 0 else { return nil }
		let scale = min(1, 960 / max(size.width, size.height))
		return CGSize(width: size.width * scale, height: size.height * scale)
	}
	private var request = UUID()
	private(set) var revision = UUID()
	var hasFile: Bool { file != nil }
	var changed: (([CaptionCue]) -> Void)?
	var limit = ProjectTime.zero

	func update(_ ranges: [CMTimeRange]) {
		self.ranges = ranges
		guard hasFile || !inherited.isEmpty else { return }
		refresh()
	}

	private func refresh() {
		revision = UUID()
		if hasFile {
			cues = map.project(ranges)
		} else {
			cues = boardClock ? inherited : ClipCaptionMap(source: inherited).project(ranges, joinFragments: true)
		}
		changed?(cues)
	}

	func trim(_ cuts: SilenceTimeMap) {
		guard hasFile else { return }
		let timeline = ClipEditTimeline(sourceRanges: ranges)
		pendingTrim = true
		let whole = ProjectTimeRange(start: .zero, duration: ProjectTime(timeline.duration))
		update(cuts.retained(in: whole).flatMap { timeline.sourceRanges(in: $0.cmTimeRange) })
	}

	func appendedCues(_ segments: [SourceSegment]) -> [CaptionCue] {
		includeOnAppend ? projectCues(segments) : []
	}

	func projectCues(_ segments: [SourceSegment]) -> [CaptionCue] {
		return map.project(segments.map { $0.sourceRange.cmTimeRange })
	}

	func remove() {
		clearImportFeedback()
		request = UUID()
		reading = false
		file = nil
		pendingTrim = false
		map = ClipCaptionMap(source: [])
		includeOnAppend = false
		refresh()
	}

	func load(_ url: URL) async {
		clearImportFeedback()
		let id = UUID()
		failure = nil
		request = id
		reading = true
		defer { if request == id { reading = false } }
		let scoped = url.startAccessingSecurityScopedResource()
		defer { if scoped { url.stopAccessingSecurityScopedResource() } }
		do {
			let parsed = try await ProjectImportCoordinator.readCaptions(at: url, limit: limit)
			guard id == request, !Task.isCancelled else { return }
			if let problem = parsed.issues.first {
				throw CaptionFileError.malformedCue(problem.number, problem.message)
			}
			guard !parsed.cues.isEmpty else { throw CaptionFileError.noCues }
			let incoming = ClipCaptionMap(source: parsed.cues)
			let projected = incoming.project(ranges)
			guard !projected.isEmpty else {
				throw ExportProblem("No captions match this clip. Choose a file timed to the original recording.")
			}
			map = incoming
			file = url
			includeOnAppend = false
			revision = UUID()
			cues = projected
			changed?(projected)
			pendingImport = cues.count == 1 ? "1 caption imported" : "\(cues.count.formatted()) captions imported"
		} catch {
			guard id == request, !Task.isCancelled else { return }
			failure = ApplicationMessageDescriptor(title: "Couldn’t Import Captions", message: error.localizedDescription)
		}
	}

	func status(_ message: String) {
		guard NSApp?.isActive == true, !AudioCaptureSession.suppressesAnnouncements else { return }
		var text = AttributedString(message)
		text.accessibilitySpeechAnnouncementPriority = .high
		AccessibilityNotification.Announcement(text).post()
	}

	func export(name: String, range: ProjectTimeRange?, valid: Bool, owner: ProjectController?, selectionUnchanged: @escaping () -> Bool) {
		guard let origin = NSApp.keyWindow else { return }
		guard valid else {
			failure = .init(title: "Couldn’t Export Captions", message: "Set both In and Out, or clear both markers.")
			return
		}
		let selection = CaptionFileCodec.cues(cues, within: range)
		guard !selection.isEmpty else {
			failure = .init(title: "No Captions in Selection", message: "Change In and Out to include at least one caption.")
			return
		}
		do {
			var project = TrimatoProject(name: name)
			try project.addCaptionCues(selection)
			let session = ExporterSession(.captions, origin: origin, name: name, project: project,
				projectURL: owner?.projectSaveCoordinator?.projectURL, bookmark: owner?.project.recordingsFolderBookmark,
				urls: [:])
			session.additionalSources = [file].compactMap { $0 }
			if let file, CaptionFileFormat.format(for: file) == .subRip { session.textFormat = .subRip }
			let version = revision
			session.valid = { [weak self] in self?.revision == version && selectionUnchanged() }
			session.present()
		} catch {
			failure = .init(title: "Couldn’t Export Captions", message: error.localizedDescription)
		}
	}
}

struct ClipCaptionControls: View {
	@ObservedObject var captions: ClipCaptionSession
	let ready: Bool
	let canAppend: Bool
	let export: () -> Void
	var body: some View {
		Button("Import Captions…") { captions.choosing = true }
			.disabled(!ready || captions.reading || captions.choosing)
		Button("Remove Captions") {
			captions.remove()
			captions.status("Captions removed")
		}.disabled(!ready || !captions.hasFile || captions.reading)
		if canAppend && captions.hasFile {
			Toggle("Include Captions When Appending", isOn: $captions.includeOnAppend)
				.disabled(captions.cues.isEmpty || captions.reading)
		}
		Button("Export Captions…", action: export)
			.disabled(!ready || captions.cues.isEmpty || captions.reading)
	}
}

struct ClipCaptionImporter: ViewModifier {
	@ObservedObject var captions: ClipCaptionSession
	let owner: () -> NSWindow?
	@State private var picker: NSOpenPanel?

	func body(content: Content) -> some View {
		content
			.onChange(of: captions.choosing) { _, choosing in
				guard choosing else { return }
				captions.clearImportFeedback()
				guard let window = owner(), window.attachedSheet == nil else {
					captions.choosing = false
					return
				}
				let panel = NSOpenPanel()
				let revision = captions.revision
				ClipOpenFilter.captions.configure(panel)
				picker = panel
				panel.begin { [weak window] response in
					picker = nil
					captions.choosing = false
					guard response == .OK, let url = panel.url, let window, window.isVisible else { return }
					guard captions.revision == revision else {
						captions.failure = .init(title: "Couldn’t Open Captions", message: "The clip changed. Choose the caption file again.")
						return
					}
					guard ClipOpenFilter.captions.accepts(url) else {
						captions.failure = .init(title: "Couldn’t Open Captions", message: "Choose an SRT or VTT file.")
						return
					}
					Task { await captions.load(url) }
				}
			}
			.onChange(of: captions.pendingImport) { _, message in
				if message != nil { deliverWhenReady() }
			}
			.onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
				.merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification),
					NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))) { _ in
				if captions.pendingImport != nil { deliverWhenReady() }
			}
			.onDisappear {
				picker?.cancel(nil)
				captions.clearImportFeedback()
			}
			.applicationMessage(captions.failure) { captions.failure = nil }
	}

	private func deliverWhenReady() {
		Task { @MainActor in
			await Task.yield()
			guard let window = owner(), window.isVisible else { return }
			captions.deliverImport(ready: NSApp.isActive && window.isKeyWindow && window.attachedSheet == nil &&
				NSApp.modalWindow == nil && !AudioCaptureSession.suppressesAnnouncements) { message in
				NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
					.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue
				])
			}
		}
	}
}
