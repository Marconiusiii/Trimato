import AppKit
import Combine
import SwiftUI

@MainActor
final class TrackCuttingBoardWindowRegistry: ObservableObject {
    static let shared = TrackCuttingBoardWindowRegistry()
    @Published private(set) var activeEditor: TrackCuttingBoardWindowController? {
        didSet {
            playerChanges = activeEditor?.player.objectWillChange.receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var playerChanges: AnyCancellable?
    private struct Key: Hashable {
        let controller: ObjectIdentifier
        let track: UUID
    }
    private var editors: [Key: TrackCuttingBoardWindowController] = [:]

    var activePlayer: ProjectPlayerViewModel? {
        guard let editor = activeEditor, editor.acceptsKeyboardCommands else { return nil }
        return editor.player
    }

    @discardableResult
    func open(controller: ProjectController, track: TimelineTrack) -> TrackCuttingBoardWindowController {
        let key = Key(controller: ObjectIdentifier(controller), track: track.id)
        if let editor = editors[key], editor.session.controller === controller {
            editor.showAndFocus()
            return editor
        }
        let editor = TrackCuttingBoardWindowController(session: TrackEffectsSession(controller: controller, track: track))
        editors[key] = editor
        editor.onKeyChange = { [weak self, weak editor] active in
            guard let self, let editor else { return }
            if active { activeEditor = editor }
            else if activeEditor === editor { activeEditor = nil }
        }
        editor.onClose = { [weak self, weak editor] in
            guard let self, let editor else { return }
            if activeEditor === editor { activeEditor = nil }
            if editors[key] === editor { editors[key] = nil }
        }
        editor.showAndFocus()
        return editor
    }

    func close(for controller: ProjectController) {
        for editor in Array(editors.values) where editor.session.controller === controller {
            editor.window?.close()
        }
    }
}

/// Uses the same native window lifecycle as the Audio and Video Cutting Boards.
@MainActor
final class TrackCuttingBoardWindowController: NSWindowController, NSWindowDelegate {
    let session: TrackEffectsSession
    let player = ProjectPlayerViewModel()
    var onKeyChange: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    private var projectChanges: AnyCancellable?

    var acceptsKeyboardCommands: Bool {
        guard let window else { return false }
        return window.isKeyWindow && window.attachedSheet == nil && NSApp.modalWindow == nil &&
            QuitReviewState.shared.coordinator == nil
    }

    init(session: TrackEffectsSession) {
        self.session = session
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "\(session.track.name) (Track Cutting Board)"
        window.collectionBehavior.formUnion([.participatesInCycle, .fullScreenAuxiliary])
        window.isExcludedFromWindowsMenu = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 620)
        window.center()
        super.init(window: window)
        window.delegate = self
        let root = TrackCuttingBoardView(session: session, player: player)
            .editorAppearance()
            .blocksEditingDuringQuit()
            .focusedObject(session.controller)
            .onExitCommand { [weak window] in
                guard window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
                window?.performClose(nil)
            }
            .onCommand(#selector(NSDocument.save(_:))) { session.controller.saveProjectDocument() }
            .onCommand(#selector(NSDocument.saveAs(_:))) { session.controller.saveProjectDocumentAs() }
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        player.scopeCuttingBoardKeyboardCommands(to: window)
        projectChanges = session.controller.document.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                guard session.controller.project.track(id: session.track.id) != nil else {
                    window.close()
                    return
                }
                session.refresh()
                window.title = "\(session.track.name) (Track Cutting Board)"
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showAndFocus() {
        if let window, let screen = window.screen ?? NSScreen.main {
            window.setFrame(ClipEditorLayout.fitting(window.frame, in: screen.visibleFrame), display: false)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        session.controller.projectPlayer?.stopMixerPlayback()
        ExternalMediaOpenCoordinator.shared.activate(controller: session.controller)
        onKeyChange?(true)
    }

    func windowDidResignKey(_ notification: Notification) { onKeyChange?(false) }
    func windowDidEndSheet(_ notification: Notification) { onKeyChange?(window?.isKeyWindow == true) }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { session.controller.mixerUndoManager }

    func windowWillClose(_ notification: Notification) {
        player.scopeKeyboardCommands(to: { false })
        player.stopMixerPlayback()
        player.cancelPreparation()
        projectChanges = nil
        onKeyChange?(false)
        onClose?()
        onClose = nil
        onKeyChange = nil
    }
}
