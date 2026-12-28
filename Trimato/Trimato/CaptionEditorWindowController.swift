import AppKit
import Combine
import SwiftUI

@MainActor
final class CaptionEditorWindowCoordinator: ObservableObject {
    private enum FocusOrigin {
        case editor
        case timeline(CaptionCue.ID)
    }

    private weak var controller: ProjectController?
    @Published private(set) var activeSession: CaptionEditorWindowSession?

    init(controller: ProjectController) {
        self.controller = controller
    }

    func openNew() {
        guard let controller, let range = controller.captionDraftRange else {
            controller?.presentedError = ProjectPresentedError(
                title: "Caption Needs In and Out Points",
                message: "Mark an In point and an Out point in the Editor before adding a caption."
            )
            return
        }
        open(cue: nil, range: range, origin: .editor)
    }

    func open(cue: CaptionCue) {
        if controller?.project.descriptionTranscriptTrack?.captionCues.contains(where: { $0.id == cue.id }) == true {
            controller?.requestRecording(.audioDescription, cue: cue)
            return
        }
        open(
            cue: cue,
            range: ProjectTimeRange(start: cue.start, duration: cue.duration),
            origin: .timeline(cue.id)
        )
    }

    func close() {
        activeSession?.cancel()
    }

	func review(_ report: CaptionImportReport, finished: @escaping () -> Void) {
		guard let controller, !report.rows.isEmpty else { finished(); return }
		controller.openToolPane(.caption, replacingCurrent: true) { [weak self] in
			self?.review(report, at: 0, finished: finished)
		}
	}

	private func review(_ report: CaptionImportReport, at index: Int, finished: @escaping () -> Void) {
		guard let controller else { return }
		controller.stopCaptionPlayback()
		let row = report.rows[index]
		let issue = row.issue
		let session = CaptionEditorWindowSession(
			cue: nil, range: ProjectTimeRange(start: .zero, duration: .zero),
			review: row, remaining: report.rows.count - index,
			playhead: { [weak controller] in controller?.timelinePlayhead ?? .zero },
			limit: { [weak controller] in controller?.project.nonCaptionDuration ?? .zero },
			controller: controller,
			save: { [weak controller] text, range, ids in
				try controller?.addReviewedCaption(CaptionCue(start: range.start, end: range.end, text: text,
					identifier: issue.identifier, webVTTSettings: issue.settings), connectedTo: ids)
			},
			play: { [weak controller] range in controller?.playCaptionRange(range) },
			finished: { [weak self] in self?.finish() }
		)
		session.advanceReview = { [weak self, weak controller, weak session] in
			guard let self, let session, self.activeSession === session else { return }
			if index + 1 == report.rows.count {
				session.cancel()
			} else {
				session.finishOnce()
				self.review(report, at: index + 1, finished: finished)
				controller?.requestToolFocus()
			}
		}
		present(session, finished: finished)
	}

	private func present(_ session: CaptionEditorWindowSession, editingID: UUID? = nil, finished: @escaping () -> Void) {
		guard let controller else { return }
		session.closeAction = { [weak self, weak controller, weak session] in
			guard let self, let controller, let session, self.activeSession === session else { return }
			session.finishOnce()
			self.activeSession = nil
			controller.captionHasPendingEdits = nil
			controller.setCaptionEditorOpen(false)
			if controller.toolPane == .caption { controller.toolPane = nil }
			Task { @MainActor [weak controller] in
				await Task.yield()
				if let controller, controller.toolPane == nil { finished() }
			}
		}
		activeSession = session
		controller.captionHasPendingEdits = { [weak session] in session?.hasPendingQuitEdits == true }
		controller.setCaptionEditorOpen(true, editingID: editingID)
	}

    private func open(cue: CaptionCue?, range: ProjectTimeRange, origin: FocusOrigin) {
        guard let controller else { return }
        controller.openToolPane(.caption) { [weak self, weak controller] in
            guard let self, let controller else { return }
            controller.stopCaptionPlayback()
            let session = CaptionEditorWindowSession(
                cue: cue,
                range: range,
				playhead: { [weak controller] in controller?.timelinePlayhead ?? .zero },
				limit: { [weak controller] in controller?.project.nonCaptionDuration ?? .zero },
				controller: controller,
				save: { [weak controller] text, edited, ids in
                    guard let controller else { return }
					if var cue {
						guard controller.project.captionCue(id: cue.id) == cue else {
							throw QuitDraftError(message: "This caption changed on the timeline. Reopen it before editing.")
						}
						cue.text = text
						cue.start = edited.start
						cue.end = edited.end
                        try controller.updateCaptionCue(cue, connectedTo: ids)
                    } else {
						_ = try controller.addCaptionCue(start: edited.start, end: edited.end, text: text, connectedTo: ids)
                        controller.clearCaptionMarkers()
                    }
                },
				play: { [weak controller] edited in controller?.playCaptionRange(edited) },
                finished: { [weak self] in self?.finish() }
            )
			self.present(session, editingID: cue?.id) { [weak self] in
				self?.restoreFocus(origin: origin)
			}
        }
    }

    private func finish() {
        controller?.stopCaptionPlayback()
    }

    private func restoreFocus(origin: FocusOrigin) {
        switch origin {
        case .editor:
            controller?.requestEditorFocusRestore()
        case .timeline(let cueID):
            controller?.requestTimelineFocusRestore(to: .caption(cueID))
        }
    }

}

@MainActor
final class CaptionEditorWindowSession: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
	struct Boundary: Equatable {
		private var exact: ProjectTime
		private var formatted: String
		var input: String

		init(_ time: ProjectTime, precision: Bool = AppPreferences.showMilliseconds()) {
			exact = time
			formatted = RecordingTimeFormat(milliseconds: precision).format(time.seconds)
			input = formatted
		}

		var value: ProjectTime? {
			if input == formatted { return exact }
			let fields = input.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
			guard fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isNumber || $0 == "." } }),
				let seconds = try? RecordingTimeFormat().parseStrategy.parse(input) else { return nil }
			return ProjectTime(value: Int64((seconds * Double(ProjectTime.defaultTimescale)).rounded()), timescale: ProjectTime.defaultTimescale)
		}
	}

	private let initialStart: Boundary
	private let initialEnd: Boundary
	let reviewDetail: String?
	var advanceReview: (() -> Void)?
	private let playhead: () -> ProjectTime
	private let limit: () -> ProjectTime
	@Published var start: Boundary { didSet { refreshOptions() } }
	@Published var end: Boundary { didSet { refreshOptions() } }
    let actionTitle: String
    @Published var text: String
    @Published private(set) var errorMessage: String?
    var closeAction: (() -> Void)?

    private let initialText: String
	private let saveAction: (String, ProjectTimeRange, [UUID]) throws -> Void
	private weak var controller: ProjectController?
	private var updates: AnyCancellable?
	private var initialConnection: [UUID] = []
	@Published private var chosenConnection: [UUID]?

	@Published private(set) var options: [CaptionConnectionOption] = []
	private var savedConnection: [UUID]?

	private func refreshOptions() {
		let range = try? validatedRange()
		let next = range.flatMap { controller?.project.captionOptions(in: $0) } ?? []
		if options != next { options = next }
	}

	var connection: [UUID] {
		get {
			guard let controller else { return [] }
			return controller.project.captionConnection(options: options, preferring: chosenConnection ?? savedConnection)
		}
		set {
			chosenConnection = newValue
			errorMessage = nil
		}
	}
	private let playAction: (ProjectTimeRange) -> Void
    private var finishedAction: (() -> Void)?

	convenience init(
		cue: CaptionCue?, range: ProjectTimeRange,
		review: CaptionImportReport.Row? = nil, remaining: Int = 0,
		playhead: @escaping () -> ProjectTime = { .zero },
		limit: @escaping () -> ProjectTime = { ProjectTime(seconds: 359_999_999) },
		save: @escaping (String, ProjectTimeRange) throws -> Void,
		play: @escaping (ProjectTimeRange) -> Void, finished: @escaping () -> Void
	) {
		self.init(cue: cue, range: range, review: review, remaining: remaining, playhead: playhead,
			limit: limit, controller: nil, save: { text, range, _ in try save(text, range) }, play: play, finished: finished)
	}

    init(
        cue: CaptionCue?,
        range: ProjectTimeRange,
		review: CaptionImportReport.Row? = nil, remaining: Int = 0,
		playhead: @escaping () -> ProjectTime = { .zero },
		limit: @escaping () -> ProjectTime = { ProjectTime(seconds: 359_999_999) },
		controller: ProjectController?,
		save: @escaping (String, ProjectTimeRange, [UUID]) throws -> Void,
		play: @escaping (ProjectTimeRange) -> Void,
        finished: @escaping () -> Void
    ) {
		if let review {
			title = "Review Caption \(review.issue.number)"
			reviewDetail = "\(review.file). \(review.issue.message) \(remaining == 1 ? "Last caption to review." : "\(remaining) captions left to review.")"
		} else {
			title = cue == nil ? "New Caption" : "Edit Caption"
			reviewDetail = nil
		}
		actionTitle = cue == nil ? "Add Caption" : "Update Caption"
		initialText = review?.issue.text ?? cue?.text ?? ""
		text = initialText
		self.playhead = playhead
		self.limit = limit
		func boundary(_ value: ProjectTime?, fallback: ProjectTime) -> Boundary {
			guard review != nil else { return Boundary(fallback) }
			var result = Boundary(value ?? .zero)
			if value == nil { result.input = "" }
			return result
		}
		initialStart = boundary(review?.issue.start, fallback: range.start)
		initialEnd = boundary(review?.issue.end, fallback: range.end)
		start = initialStart
		end = initialEnd
        saveAction = save
        playAction = play
        finishedAction = finished
		self.controller = controller
		savedConnection = cue.flatMap { controller?.project.captionConnections[$0.id] }
		refreshOptions()
		initialConnection = connection
		updates = controller?.document.objectWillChange.receive(on: RunLoop.main)
			.sink { [weak self] in self?.refreshOptions() }
    }

    var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

	var hasPendingQuitEdits: Bool {
		func changed(_ current: Boundary, _ initial: Boundary) -> Bool {
			current.value != initial.value || (current.value == nil && current.input != initial.input)
		}
		return (chosenConnection != nil && connection != initialConnection) || text != initialText || changed(start, initialStart) || changed(end, initialEnd)
	}

	func validatedRange() throws -> ProjectTimeRange {
		guard let first = start.value, let last = end.value else {
			throw QuitDraftError(message: "Enter the In and Out times in seconds or as a timecode.")
		}
		guard last > first else { throw QuitDraftError(message: "Set Out after In.") }
		guard last <= limit() else { throw QuitDraftError(message: "Set Out at or before the end of the project media.") }
		return ProjectTimeRange(start: first, duration: last - first)
	}

	func setFromPlayhead(inPoint: Bool) {
		let point = Boundary(playhead())
		if inPoint { start = point } else { end = point }
		errorMessage = nil
	}

	func moveToPlayhead() {
		do {
			let range = try validatedRange()
			let destination = playhead()
			guard destination + range.duration <= limit() else {
				throw QuitDraftError(message: "Move the playhead earlier so the caption fits in the project.")
			}
			start = Boundary(destination)
			end = Boundary(destination + range.duration)
			errorMessage = nil
		} catch { errorMessage = error.localizedDescription }
	}

    func saveForQuit() throws {
        guard canSave else { throw QuitDraftError(message: "Enter caption text before saving.") }
		let range = try validatedRange()
		let selected = connection
		refreshOptions()
		guard connection == selected else {
			throw QuitDraftError(message: "The timeline changed. Check Connected Clip before saving.")
		}
		try saveAction(text, range, selected)
    }

    func save() {
        guard canSave else { return }
        do {
			try saveForQuit()
			(advanceReview ?? closeAction)?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

	func play() {
		do {
			let range = try validatedRange()
			errorMessage = nil
			playAction(range)
		} catch { errorMessage = error.localizedDescription }
	}

    func insert(_ insertion: String) {
        if text.isEmpty {
            text = insertion
        } else if text.last?.isWhitespace == true {
            text += insertion
        } else {
            text += " " + insertion
        }
    }

    func dismissError() { errorMessage = nil }
    func cancel() { closeAction?() }

    func finishOnce() {
		advanceReview = nil
        closeAction = nil
        let action = finishedAction
        finishedAction = nil
        action?()
    }
}

struct CaptionEditorView: View {
    @AppStorage(AppPreferenceKey.showMilliseconds) private var showMilliseconds = true
    @ObservedObject var session: CaptionEditorWindowSession
    let focusRevision: Int
    let cancel: () -> Void
    @Environment(\.controlActiveState) private var windowActivity
    @State private var appliedFocusRevision: Int?
    @FocusState private var textFocused: Bool

    private var actions: some View {
        HStack {
            Spacer()
			Button(session.reviewDetail == nil ? "Cancel" : "Stop Reviewing", action: cancel)
                .keyboardShortcut(.cancelAction)
			if let advance = session.advanceReview {
				Button("Skip Caption", action: advance)
			}
            NativeDefaultButton(
                title: session.actionTitle,
                isEnabled: session.canSave,
                action: session.save
            )
            ContextualHelpButton(topic: .captioner)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            actions
                .padding(.horizontal, EditorTheme.dialogPadding)
                .padding(.vertical, EditorTheme.sectionSpacing)
                .background(EditorTheme.raisedSurface)
        }
        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
		VStack(alignment: .leading, spacing: 8) {
            Text(session.title)
                .editorFont(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

			if let detail = session.reviewDetail { Text(detail).editorFont(.body).fixedSize(horizontal: false, vertical: true) }
			HStack {
				LabeledContent("In Time") {
					TextField("", text: $session.start.input).labelsHidden()
				}
				Button("Set In at Playhead") { session.setFromPlayhead(inPoint: true) }
			}
			HStack {
				LabeledContent("Out Time") {
					TextField("", text: $session.end.input).labelsHidden()
				}
				Button("Set Out at Playhead") { session.setFromPlayhead(inPoint: false) }
			}
			.onChange(of: session.start) { _, _ in session.dismissError() }
			.onChange(of: session.end) { _, _ in session.dismissError() }
			Picker("Connected Clip", selection: $session.connection) {
				if session.options.isEmpty {
					Text("No Overlapping Clip").tag([UUID]())
				}
				ForEach(session.options) { option in
					Text(option.label).tag(option.id)
				}
			}
			.pickerStyle(.menu)
			.disabled(session.options.isEmpty)
			Button("Move Caption to Playhead", action: session.moveToPlayhead)
			LabeledContent("Caption Text") {
				TextEditor(text: $session.text)
					.editorFont(.body)
					.focused($textFocused)
					.frame(minHeight: 80, idealHeight: 180, maxHeight: .infinity)
			}
			.onChange(of: showMilliseconds) { _, precision in
				if let start = session.start.value { session.start = .init(start, precision: precision) }
				if let end = session.end.value { session.end = .init(end, precision: precision) }
			}

            Menu("Insert Caption Description") {
                Button("Music Description") { session.insert("[music description]") }
                Button("Sound Description") { session.insert("[sound description]") }
                Button("Lyrics") { session.insert("♪ lyrics ♪") }
            }

            if let errorMessage = session.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(errorMessage)
                    Button("Dismiss Error", action: session.dismissError)
                }
            }

            Button("Play Selection", action: session.play)

        }
        .padding(EditorTheme.dialogPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
		.pendingQuitDraft([session.text, session.start.input, session.end.input, session.connection.map(\.uuidString).joined()], pending: session.hasPendingQuitEdits,
			validate: {
				guard session.canSave else { throw QuitDraftError(message: "Enter caption text before saving.") }
				_ = try session.validatedRange()
			},
            apply: { try session.saveForQuit(); session.cancel() })
        .navigationTitle(session.title)
        .task(id: windowActivity == .key ? focusRevision : nil) {
            guard windowActivity == .key, appliedFocusRevision != focusRevision else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            appliedFocusRevision = focusRevision
            textFocused = true
        }
    }
}
