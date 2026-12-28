import Foundation

nonisolated enum TimelineElementAccessibilityIdentifier {
    private static let clipPrefix = "trimato.timeline.clip."
    private static let transitionPrefix = "trimato.timeline.transition."
    private static let captionPrefix = "trimato.timeline.caption."

    static func clip(_ id: UUID) -> String {
        clipPrefix + id.uuidString
    }

    static func transition(_ id: UUID) -> String {
        transitionPrefix + id.uuidString
    }

    static func caption(_ id: UUID) -> String { captionPrefix + id.uuidString }

    static func selection(from identifier: String?) -> TimelineElementSelection? {
        guard let identifier else { return nil }
        if identifier.hasPrefix(clipPrefix),
           let id = UUID(uuidString: String(identifier.dropFirst(clipPrefix.count))) {
            return .clip(id)
        }
        if identifier.hasPrefix(transitionPrefix),
           let id = UUID(uuidString: String(identifier.dropFirst(transitionPrefix.count))) {
            return .transition(id)
        }
        if identifier.hasPrefix(captionPrefix),
           let id = UUID(uuidString: String(identifier.dropFirst(captionPrefix.count))) {
            return .caption(id)
        }
        return nil
    }
}

import AppKit
import SwiftUI
import Combine
import OSLog

@MainActor
enum TimelineFocusDiagnostics {
    private static let logger = Logger(subsystem: "com.marconius.trimato", category: "TimelineFocusDiagnostics")

    static func record(_ message: @autoclosure () -> String) {
        #if DEBUG
        let entry = message()
        logger.notice("\(entry, privacy: .public)")
        #endif
    }

    static func windowState(_ window: NSWindow?) -> String {
        guard let window else { return "window=nil" }
        let responder = window.firstResponder.map { "\(type(of: $0)):\(ObjectIdentifier($0))" } ?? "nil"
        return "window=\(window.windowNumber) key=\(window.isKeyWindow) sheet=\(window.attachedSheet != nil) responder=\(responder)"
    }
}

nonisolated enum NativeContextMenuShortcut {
    static func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.command, .control, .option, .shift])
        return (keyCode == 36 || keyCode == 76) && relevant == .control
    }
}

/// Report whether a menu opened. An unavailable VoiceOver target must not
/// be replaced with a cached keyboard selection.
@MainActor
enum TimelineContextMenuRouting {
    static func present(voiceOver: Bool, accessibilityFocus: TimelineElementSelection?,
                        keyboardFocus: TimelineElementSelection?,
                        show: (TimelineElementSelection?) -> Bool) -> Bool {
        if voiceOver {
            guard let accessibilityFocus else { return false }
            return show(accessibilityFocus)
        }
        return show(keyboardFocus)
    }
}

nonisolated enum TimelineKeyAction: Equatable {
    case toggleSelection, toggleMovement, beginMovement, finishMovement, cancelMovement, delete
    case openEditor, earlier, later, copy, paste, moveAfter, previewBefore, previewAfter

    static func resolve(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isMoving: Bool, allowsNudging: Bool = false, characters: String? = nil) -> Self? {
        let modifiers = modifiers.intersection([.command, .control, .option, .shift])
        if modifiers == .command {
            if keyCode == 8 { return .copy }
            if keyCode == 9 { return .paste }
        }
        if modifiers == [.command, .option], keyCode == 9 { return .moveAfter }
        guard modifiers.isEmpty else { return nil }
        if let characters, !characters.isEmpty {
            if characters.lowercased() == "s" { return .toggleSelection }
        } else if keyCode == 1 {
            return .toggleSelection
        }
        switch keyCode {
        case 51, 117: return .delete
        case 49: return .toggleMovement
        case 36, 76: return .openEditor
        case 53: return isMoving ? .finishMovement : nil
        case 123, 126: return isMoving || allowsNudging ? .earlier : nil
        case 124, 125: return isMoving || allowsNudging ? .later : nil
        default: return nil
        }
    }

    static func target(voiceOver: Bool, accessibilityFocus: TimelineElementSelection?, keyboardFocus: TimelineElementSelection?, editingText: Bool, mouseFocus: TimelineElementSelection? = nil) -> TimelineElementSelection? {
        // Editing keys belong to the native text responder, even if a Timeline
        // selection or mouse press was recorded before the editor took focus.
        guard !editingText else { return nil }
        if voiceOver { return accessibilityFocus }
        return mouseFocus ?? keyboardFocus
    }
}

@MainActor
final class TimelineNativeFocus {
    private var observedVoiceOverSelection: TimelineElementSelection?
    private var voiceOverOwner: UUID?
    private(set) var keyboardSelection: TimelineElementSelection?
    private var keyboardOwner: UUID?
    var commandFocusProvider: () -> WorkspaceVoiceOverCommandFocus? = { nil }
    var didObserveKeyboardFocus: ((TimelineElementSelection) -> Void)?

    var voiceOverSelection: TimelineElementSelection? {
        if let commands = commandFocusProvider() {
            guard let voiceOverOwner, commands.owner == .timeline(voiceOverOwner) else { return nil }
        }
        return observedVoiceOverSelection
    }

    func record(_ selection: TimelineElementSelection, owner: UUID, focused: Bool, voiceOver: Bool) {
        TimelineFocusDiagnostics.record("observed selection=\(selection) owner=\(owner) voiceOver=\(voiceOver) focused=\(focused)")
        if voiceOver {
            if focused {
                voiceOverOwner = owner
                observedVoiceOverSelection = selection
                commandFocusProvider()?.claim(.timeline(owner))
            } else if voiceOverOwner == owner, observedVoiceOverSelection == selection {
                voiceOverOwner = nil
                observedVoiceOverSelection = nil
                commandFocusProvider()?.release(.timeline(owner))
            }
        } else {
            if focused { keyboardOwner = owner; keyboardSelection = selection }
            else if keyboardOwner == owner, keyboardSelection == selection { keyboardOwner = nil; keyboardSelection = nil }
        }
        if focused && !voiceOver { didObserveKeyboardFocus?(selection) }
    }

    func remove(owner: UUID, selection: TimelineElementSelection? = nil) {
        if voiceOverOwner == owner, selection == nil || observedVoiceOverSelection == selection {
            voiceOverOwner = nil
            observedVoiceOverSelection = nil
            commandFocusProvider()?.release(.timeline(owner))
        }
        if keyboardOwner == owner, selection == nil || keyboardSelection == selection {
            keyboardOwner = nil
            keyboardSelection = nil
        }
    }
}

@MainActor
final class TimelineInputScope {
    let id = UUID()
    weak var view: NSView?
    var nativeFocus: TimelineNativeFocus?
}

@MainActor
enum TimelineKeyboardFocus {
    static var scopes: [UUID: TimelineInputScope] = [:]

    static func selection(in window: NSWindow, voiceOver: Bool) -> TimelineElementSelection? {
        guard window.isKeyWindow else { return nil }
        return scopes.values.lazy.filter { $0.view?.window === window }.compactMap {
            voiceOver ? $0.nativeFocus?.voiceOverSelection : $0.nativeFocus?.keyboardSelection
        }.first
    }

    static var isInTimeline: Bool {
        scopes.values.contains { scope in
            guard scope.view?.window?.isKeyWindow == true else { return false }
            return NSWorkspace.shared.isVoiceOverEnabled
                ? scope.nativeFocus?.voiceOverSelection != nil
                : scope.nativeFocus?.keyboardSelection != nil
        }
    }
}

struct TimelineKeyboardBridge: NSViewRepresentable {
    let accessibilitySelection: TimelineElementSelection?
    let keyboardSelection: TimelineElementSelection?
    let movingClipID: UUID?
    var nativeFocus: TimelineNativeFocus? = nil
	var allowsCaptionSelection = false
    var isMoving: Bool { movingClipID != nil }
    var allowsNudging: (TimelineElementSelection) -> Bool = { _ in false }
    var contains: (TimelineElementSelection) -> Bool = { _ in true }
    let perform: (TimelineKeyAction, TimelineElementSelection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityElement(false)
        context.coordinator.install(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.bridge = self
        context.coordinator.scope.nativeFocus = nativeFocus
        nativeFocus?.commandFocusProvider = { [weak view] in
            view?.window.map { WorkspaceVoiceOverCommandFocus.forWindow($0) }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

    final class Coordinator: NSObject {
        let scope = TimelineInputScope()
        var bridge: TimelineKeyboardBridge?
        var monitor: Any?
        var menuDepth = 0
        var consumedKeys: Set<UInt16> = []
        var mouseSource: TimelineElementSelection?
        var mouseMovementStarted = false
        var mousePressID = UUID()

        func install(_ view: NSView) {
            scope.view = view
            TimelineKeyboardFocus.scopes[scope.id] = scope
            NotificationCenter.default.addObserver(self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned), name: NSWindow.didResignKeyNotification, object: nil)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func handle(_ event: NSEvent) -> NSEvent? {
            guard bridge != nil, let window = scope.view?.window, window.isKeyWindow,
                  event.window == nil || event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil, menuDepth == 0 else { return event }
            if event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp {
                return handleMouse(event, in: window)
            }
            if (window.firstResponder as? NSTextView)?.isEditable == true {
                consumedKeys.remove(event.keyCode)
                clearMousePress()
                return event
            }
            if event.type == .keyDown,
               NativeContextMenuShortcut.matches(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                TimelineFocusDiagnostics.record("control-enter \(TimelineFocusDiagnostics.windowState(NSApp.keyWindow))")
                let accessibilityFocus = bridge?.nativeFocus?.voiceOverSelection
                let keyboardFocus = bridge?.nativeFocus?.keyboardSelection
                let handled = TimelineContextMenuRouting.present(voiceOver: NSWorkspace.shared.isVoiceOverEnabled,
                    accessibilityFocus: accessibilityFocus, keyboardFocus: keyboardFocus) { target in
                    guard let target, let content = window.contentView else { return false }
                    return TimelineCollectionView.showContextMenu(for: target, in: content)
                }
                if handled {
                    consumedKeys.insert(event.keyCode)
                    return nil
                }
                // The native focused button can handle its own Control-Enter
                // when the VoiceOver observation has not supplied a target.
                return event
            }
            let voiceOver = NSWorkspace.shared.isVoiceOverEnabled
            if !voiceOver, mouseSource == nil, bridge?.nativeFocus?.keyboardSelection == nil {
                return event.type == .keyUp && consumedKeys.remove(event.keyCode) != nil ? nil : event
            }
            return handleKey(event, voiceOver: voiceOver,
                             editingText: (window.firstResponder as? NSTextView)?.isEditable == true,
                             currentAccessibilityFocus: bridge?.nativeFocus?.voiceOverSelection,
                             currentKeyboardFocus: bridge?.nativeFocus?.keyboardSelection,
                             useLiveKeyboardFocus: true)
        }

        func handleKey(_ event: NSEvent, voiceOver: Bool, editingText: Bool, currentAccessibilityFocus: TimelineElementSelection? = nil,
                       currentKeyboardFocus: TimelineElementSelection? = nil,
                       useLiveKeyboardFocus: Bool = false) -> NSEvent? {
            guard let bridge else { return event }
            guard !editingText else {
                consumedKeys.remove(event.keyCode)
                clearMousePress()
                return event
            }
            if event.type == .keyUp { return consumedKeys.remove(event.keyCode) != nil ? nil : event }
            // VoiceOver's mouse cursor may remain over another clip. It must not
            // override accessibility focus, even during a remembered mouse press.
            let target = TimelineKeyAction.target(
                voiceOver: voiceOver,
                accessibilityFocus: voiceOver
                    ? (bridge.nativeFocus != nil ? bridge.nativeFocus?.voiceOverSelection : currentAccessibilityFocus)
                    : bridge.accessibilitySelection,
                keyboardFocus: useLiveKeyboardFocus ? currentKeyboardFocus : bridge.keyboardSelection,
                editingText: editingText,
                mouseFocus: mouseSource
            )
            guard let target,
                  let action = TimelineKeyAction.resolve(keyCode: event.keyCode, modifiers: event.modifierFlags, isMoving: bridge.isMoving || (mouseSource != nil && (!voiceOver || mouseSource == target)), allowsNudging: bridge.allowsNudging(target), characters: event.charactersIgnoringModifiers) else { return event }
            if action == .toggleSelection {
				switch target {
				case .clip: break
				case .caption where bridge.allowsCaptionSelection: break
				default: return event
				}
            }
            guard bridge.contains(target) else {
                if voiceOver { consumedKeys.insert(event.keyCode); return nil }
                return event
            }
            if voiceOver, mouseSource != target || action == .toggleMovement || action == .finishMovement { clearMousePress() }
            if case .transition = target, action != .openEditor, action != .delete { return event }
            consumedKeys.insert(event.keyCode)
            if !event.isARepeat || action == .earlier || action == .later {
                if mouseSource != nil, action == .earlier || action == .later { beginMouseMovement() }
                bridge.perform(action, target)
            }
            return nil
        }

        func handleMouse(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            guard let bridge, let content = window.contentView else { return event }
            let row = TimelineCollectionButton.item(at: event.locationInWindow, in: content)
            switch event.type {
            case .leftMouseDown:
                // Preserve control-click and the native context menu.
                guard event.modifierFlags.intersection([.command, .option, .control, .shift]) != .control,
                      let target = row?.selection, case .clip = target else { return event }
                mouseSource = target
                mouseMovementStarted = false
                let request = UUID()
                mousePressID = request
                // A short ordinary click still opens Cutting Board. A held mouse
                // press (including VoiceOver's sticky mouse command) picks up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.mousePressID == request, self.mouseSource != nil else { return }
                    self.beginMouseMovement()
                }
                return nil
            case .leftMouseDragged:
                guard mouseSource != nil else { return event }
                beginMouseMovement()
                if let row, let target = row.selection {
                    let rect = row.convert(row.bounds, to: nil)
                    bridge.perform(event.locationInWindow.x <= rect.midX ? .previewBefore : .previewAfter, target)
                }
                return nil
            case .leftMouseUp:
                guard let source = mouseSource else { return event }
                let wasMoving = mouseMovementStarted
                clearMousePress()
                if wasMoving { bridge.perform(.finishMovement, source) }
                else if row?.selection == source { bridge.perform(.openEditor, source) }
                return nil
            default: return event
            }
        }

        private func beginMouseMovement() {
            guard !mouseMovementStarted, let source = mouseSource else { return }
            mouseMovementStarted = true
            bridge?.perform(.beginMovement, source)
        }

        private func clearMousePress() {
            mousePressID = UUID()
            mouseSource = nil
            mouseMovementStarted = false
        }

        @objc private func menuOpened(_ notification: Notification) { menuDepth += 1 }
        @objc private func menuClosed(_ notification: Notification) { menuDepth = max(menuDepth - 1, 0) }
        @objc private func windowResigned(_ notification: Notification) {
            guard let window = notification.object as? NSWindow, window === scope.view?.window else { return }
            if let id = bridge?.movingClipID { bridge?.perform(.cancelMovement, .clip(id)) }
            clearMousePress()
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            TimelineKeyboardFocus.scopes.removeValue(forKey: scope.id)
            NotificationCenter.default.removeObserver(self)
        }
    }
}

struct TimelineCollectionItemModel: Equatable {
    let selection: TimelineElementSelection
    let title: String
    let subtitle: String?
    let accessibilityValue: String
    let accessibilityHint: String
    let isSelected: Bool
    let isTransition: Bool
    var isDescription = false
    var sourceMissing = false
    var isPickedUp = false
    var isActionTarget = false

    var selectionTrait: AccessibilityTraits {
		if case .clip = selection, isSelected { return .isSelected }
		if case .caption = selection, isSelected { return .isSelected }
        return []
    }

	var selectionActionTitle: String {
		if case .caption = selection { return isSelected ? "Deselect Caption" : "Select Caption" }
		return isSelected ? "Deselect Clip" : "Select Clip"
	}
}

struct TimelineCollectionActions {
    let activate: (TimelineElementSelection) -> Void
    let focus: (TimelineElementSelection) -> Void
    let renameClip: (UUID) -> Void
    let copyClip: (UUID) -> Void
    let pasteClipAfter: (UUID) -> Void
    var toggleSelection: (UUID) -> Void = { _ in }
    var hasGroupSelection = false
	var cuttingBoardTitle: ((UUID) -> String)?
    var openSelectedClips: (UUID) -> Void = { _ in }
    var deselectAll: () -> Void = {}
    var movementTitle: ((UUID) -> String)?
    let toggleClipMovement: (UUID) -> Void
    let moveClip: (TimelineMoveDestination, UUID) -> Void
    let canMoveClip: (TimelineMoveDestination, UUID) -> Bool
	let movePlayheadToCaption: (UUID) -> Void
	var moveCaptions: (UUID) -> Void = { _ in }
	var captionSelection: Set<UUID> = []
    let delete: (TimelineElementSelection) -> Void
    let deleteMedia: (UUID) -> Void
}

struct TimelineClipsCollection: NSViewRepresentable {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    let items: [TimelineCollectionItemModel]
    let accessibilityLabel: String
    var emptyTitle: String = "No clips on this track"
    let focusRequest: Int
    let focusTarget: TimelineElementSelection?
    let listFocusRequest: Int
    let movingClipID: UUID?
    let actions: TimelineCollectionActions
    let nativeFocus: TimelineNativeFocus
    var keyboardFocusArrived: (TimelineElementSelection?, Int, Int) -> Void = { _, _, _ in }
    var isFocusRequestCurrent: () -> Bool = { true }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: 200 * textSize.scale, height: 72 * textSize.scale)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)

        let collection = TimelineCollectionView()
        collection.collectionViewLayout = layout
        collection.isSelectable = true
        collection.allowsMultipleSelection = false
        collection.backgroundColors = [.clear]
        collection.register(TimelineCollectionItem.self,
                            forItemWithIdentifier: TimelineCollectionItem.identifier)
        collection.dataSource = context.coordinator
        collection.delegate = context.coordinator
        collection.setAccessibilityIdentifier("trimato.timeline.clips")

        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.collectionView = collection
        context.coordinator.scrollView = scroll
        collection.contextMenuProvider = { [weak coordinator = context.coordinator] target in
            coordinator?.menuForSelectedItem(target: target)
        }
        collection.nativeFocus = nativeFocus
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        if let layout = context.coordinator.collectionView?.collectionViewLayout as? NSCollectionViewFlowLayout {
            let size = NSSize(width: 200 * textSize.scale, height: 72 * textSize.scale)
            if layout.itemSize != size {
                layout.itemSize = size
                layout.invalidateLayout()
            }
        }
        context.coordinator.update(from: self)
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        weak var collectionView: NSCollectionView?
        weak var scrollView: NSScrollView?
        var models: [TimelineCollectionItemModel] = []
        var actions: TimelineCollectionActions?
        var previousFocusRequest = -1
        var previousListFocusRequest = -1
        var pendingFocusTarget: TimelineElementSelection?
        private var pendingListFocus: (item: Int, list: Int)?

        override init() {
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(windowReady(_:)),
                name: NSWindow.didBecomeKeyNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowReady(_:)),
                name: NSWindow.didEndSheetNotification, object: nil)
        }

        @objc private func windowReady(_ notification: Notification) {
            guard let window = notification.object as? NSWindow, window === collectionView?.window else { return }
            schedulePendingFocus()
        }

        private func schedulePendingFocus() {
            DispatchQueue.main.async { [weak self] in self?.applyPendingFocus() }
        }

        private func applyPendingFocus() {
            guard isFocusRequestCurrent() else {
                pendingListFocus = nil
                pendingFocusTarget = nil
                return
            }
            guard let collection = collectionView, let window = collection.window,
                  window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
            if let request = pendingListFocus {
                guard request.item == previousFocusRequest, request.list == previousListFocusRequest else {
                    pendingListFocus = nil
                    return
                }
                guard window.makeFirstResponder(collection), window.firstResponder === collection else { return }
                pendingListFocus = nil
                if NSWorkspace.shared.isVoiceOverEnabled {
                    NSAccessibility.post(element: collection, notification: .focusedUIElementChanged)
                }
                reportKeyboardFocus(nil)
            } else if let target = pendingFocusTarget {
                select(target)
            }
        }

        var movingClipID: UUID?
        var emptyTitle = "No clips on this track"
        var nativeFocus: TimelineNativeFocus?
        var keyboardFocusArrived: ((TimelineElementSelection?, Int, Int) -> Void)?
        var isFocusRequestCurrent: () -> Bool = { true }

        // Track feedback follows the applied collection and keyboard focus request.
        // VoiceOver cursor observations are independent and may never change.
        private func reportKeyboardFocus(_ target: TimelineElementSelection?) {
            let itemRevision = previousFocusRequest
            let listRevision = previousListFocusRequest
            DispatchQueue.main.async { [weak self] in
                guard let self, isFocusRequestCurrent(), previousFocusRequest == itemRevision, previousListFocusRequest == listRevision,
                      let collectionView, let window = collectionView.window,
                      window.isKeyWindow, window.attachedSheet == nil else { return }
                if let target {
                    guard nativeFocus?.keyboardSelection == target,
                          models.contains(where: { $0.selection == target }) else { return }
                } else {
                    guard window.firstResponder === collectionView else { return }
                }
                keyboardFocusArrived?(target, itemRevision, listRevision)
            }
        }

        func update(from source: TimelineClipsCollection) {
            actions = source.actions
            nativeFocus = source.nativeFocus
            keyboardFocusArrived = source.keyboardFocusArrived
            isFocusRequestCurrent = source.isFocusRequestCurrent
            if !isFocusRequestCurrent() { pendingFocusTarget = nil; pendingListFocus = nil }
            nativeFocus?.didObserveKeyboardFocus = { [weak self] target in
                self?.reportKeyboardFocus(target)
            }
            movingClipID = source.movingClipID
            emptyTitle = source.emptyTitle
            collectionView?.setAccessibilityLabel(source.accessibilityLabel)
            let structureChanged = models.map(\.selection) != source.items.map(\.selection)
            models = source.items
            if structureChanged {
                TimelineFocusDiagnostics.record("collection-reload items=\(models.map(\.selection)) \(TimelineFocusDiagnostics.windowState(collectionView?.window))")
                collectionView?.reloadData()
            } else {
                for item in collectionView?.visibleItems() ?? [] {
                    guard let timelineItem = item as? TimelineCollectionItem,
                          let indexPath = collectionView?.indexPath(for: item),
                          models.indices.contains(indexPath.item) else { continue }
                    configure(timelineItem, with: models[indexPath.item])
                }
            }
            if previousFocusRequest != source.focusRequest, source.focusRequest > 0 {
                previousFocusRequest = source.focusRequest
                pendingListFocus = nil
                TimelineFocusDiagnostics.record("item-request revision=\(source.focusRequest) target=\(String(describing: source.focusTarget)) listRevision=\(source.listFocusRequest)")
                if let target = source.focusTarget {
                    let request = source.focusRequest
                    let listRequest = source.listFocusRequest
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isFocusRequestCurrent(), self.previousFocusRequest == request,
                              self.previousListFocusRequest == listRequest else { return }
                        self.pendingFocusTarget = target
                        self.select(target)
                    }
                }
            } else {
                previousFocusRequest = source.focusRequest
            }
            if previousListFocusRequest != source.listFocusRequest, source.listFocusRequest > 0 {
                previousListFocusRequest = source.listFocusRequest
                TimelineFocusDiagnostics.record("list-request revision=\(source.listFocusRequest)")
                pendingFocusTarget = nil
                pendingListFocus = (source.focusRequest, source.listFocusRequest)
            } else {
                previousListFocusRequest = source.listFocusRequest
            }
            schedulePendingFocus()
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            models.count
        }

        func collectionView(_ collectionView: NSCollectionView,
                            itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: TimelineCollectionItem.identifier,
                                               for: indexPath) as! TimelineCollectionItem
            if models.indices.contains(indexPath.item) {
                configure(item, with: models[indexPath.item])
            } else {
                item.configureEmpty(title: emptyTitle)
            }
            return item
        }

        func collectionView(_ collectionView: NSCollectionView,
                            didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard let index = indexPaths.first?.item, models.indices.contains(index) else { return }
            actions?.focus(models[index].selection)
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            willDisplay item: NSCollectionViewItem,
            forRepresentedObjectAt indexPath: IndexPath
        ) {
            TimelineFocusDiagnostics.record("will-display index=\(indexPath.item) pending=\(String(describing: pendingFocusTarget)) item=\(String(describing: (item as? TimelineCollectionItem)?.button.selection)) \(TimelineFocusDiagnostics.windowState(collectionView.window))")
            guard let target = pendingFocusTarget,
                  models.indices.contains(indexPath.item),
                  models[indexPath.item].selection == target,
                  let timelineItem = item as? TimelineCollectionItem else { return }
            DispatchQueue.main.async { [weak self, weak timelineItem] in
                guard let self, self.isFocusRequestCurrent(), self.pendingFocusTarget == target, let timelineItem,
                      timelineItem.button.selection == target else { return }
                self.pendingFocusTarget = nil
                timelineItem.button.restoreFocus(isCurrent: self.isFocusRequestCurrent)
                self.reportKeyboardFocus(target)
            }
        }

        private func configure(_ item: TimelineCollectionItem, with model: TimelineCollectionItemModel) {
            item.button.configure(model: model,
                           toggleSelection: { [weak self] id in self?.actions?.toggleSelection(id) },
                           nativeFocus: nativeFocus,
                           activate: { [weak self] selection in self?.actions?.activate(selection) },
                           focus: { [weak self] selection in self?.actions?.focus(selection) },
                           menu: { [weak self] selection in self?.makeMenu(for: selection) ?? NSMenu() })
        }

        private func select(_ target: TimelineElementSelection) {
            TimelineFocusDiagnostics.record("select target=\(target) index=\(String(describing: models.firstIndex(where: { $0.selection == target }))) \(TimelineFocusDiagnostics.windowState(collectionView?.window))")
            guard let collectionView,
                  let window = collectionView.window, window.isKeyWindow,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let index = models.firstIndex(where: { $0.selection == target }) else { return }
            let path = IndexPath(item: index, section: 0)
            // Explicit restoration replaces the old selection; selectItems adds
            // to it even though the collection allows only single user selection.
            collectionView.selectionIndexPaths = [path]
            collectionView.scrollToItems(at: [path], scrollPosition: .centeredHorizontally)
            // A missing offscreen item receives focus in willDisplay. Never force
            // nested layout from selection while SwiftUI may be rendering the host.
            if let button = (collectionView.item(at: path) as? TimelineCollectionItem)?.button {
                pendingFocusTarget = nil
                button.restoreFocus(isCurrent: isFocusRequestCurrent)
                // A repeated request can target the element already focused.
                reportKeyboardFocus(target)
            }
        }

        private func makeMenu(for selection: TimelineElementSelection) -> NSMenu {
            let menu = NSMenu()
            switch selection {
            case .clip(let id):
				add(actions?.cuttingBoardTitle?(id) ?? "Open Cutting Board", to: menu) { [weak self] in
                    guard let actions = self?.actions else { return }
                    if actions.hasGroupSelection { actions.openSelectedClips(id) }
                    else { actions.activate(selection) }
                }
                if let model = models.first(where: { $0.selection == selection }) {
                    add(model.selectionActionTitle, to: menu) { [weak self] in self?.actions?.toggleSelection(id) }
                }
                if let actions, actions.hasGroupSelection {
                    add("Deselect All Clips", to: menu, action: actions.deselectAll)
                }
                add("Rename Clip…", to: menu) { [weak self] in self?.actions?.renameClip(id) }
                menu.addItem(.separator())
                add("Copy Clip", to: menu) { [weak self] in self?.actions?.copyClip(id) }
                add("Paste Clip After", to: menu) { [weak self] in self?.actions?.pasteClipAfter(id) }
                add(actions?.movementTitle?(id) ?? (movingClipID == id ? "Finish Moving Clip" : "Select Clip for Moving"), to: menu) {
                    [weak self] in self?.actions?.toggleClipMovement(id)
                }
                let moveMenu = NSMenu(title: "Move To…")
                for destination in TimelineMoveDestination.allCases {
                    let item = add(destination.title, to: moveMenu) { [weak self] in
                        self?.actions?.moveClip(destination, id)
                    }
                    item.isEnabled = actions?.canMoveClip(destination, id) == true
                }
                let moveItem = NSMenuItem(title: "Move To…", action: nil, keyEquivalent: "")
                moveItem.submenu = moveMenu
                menu.addItem(moveItem)
                menu.addItem(.separator())
                add("Remove from Timeline", to: menu) { [weak self] in self?.actions?.delete(selection) }
                add("Delete Media", to: menu) { [weak self] in self?.actions?.deleteMedia(id) }
            case .transition:
                add("Edit Transition…", to: menu) { [weak self] in self?.actions?.activate(selection) }
                add("Delete Transition", to: menu) { [weak self] in self?.actions?.delete(selection) }
            case .marker:
                add("Edit Marker…", to: menu) { [weak self] in self?.actions?.activate(selection) }
                add("Delete Marker", to: menu) { [weak self] in self?.actions?.delete(selection) }
            case .caption(let id):
                let noun = models.first(where: { $0.selection == selection })?.isDescription == true ? "Description" : "Caption"
                add("Move Playhead to \(noun)", to: menu) { [weak self] in
                    self?.actions?.movePlayheadToCaption(id)
                }
                menu.addItem(.separator())
				if let model = models.first(where: { $0.selection == selection }), !model.isDescription {
					add(model.selectionActionTitle, to: menu) { [weak self] in self?.actions?.toggleSelection(id) }
					if let actions, !actions.captionSelection.isEmpty {
						add("Deselect All Captions", to: menu, action: actions.deselectAll)
					}
					let group = model.isSelected && (actions?.captionSelection.count ?? 0) > 1
					add(group ? "Move Selected Captions to Playhead" : "Move Caption to Playhead", to: menu) {
						[weak self] in self?.actions?.moveCaptions(id)
					}
				}
                add("Edit \(noun)…", to: menu) { [weak self] in self?.actions?.activate(selection) }
                add("Delete \(noun)", to: menu) { [weak self] in self?.actions?.delete(selection) }
            }
            return menu
        }

        func menuForSelectedItem(target: TimelineElementSelection? = nil) -> NSMenu? {
            if let target {
                guard models.contains(where: { $0.selection == target }) else { return nil }
                return makeMenu(for: target)
            }
            if NSWorkspace.shared.isVoiceOverEnabled {
                guard let target = nativeFocus?.voiceOverSelection else { return nil }
                return menuForSelectedItem(target: target)
            }
            guard let index = collectionView?.selectionIndexPaths.first?.item,
                  models.indices.contains(index) else { return nil }
            return makeMenu(for: models[index].selection)
        }

        @discardableResult
        private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) -> NSMenuItem {
            let target = TimelineMenuAction(action)
            let item = NSMenuItem(title: title, action: #selector(TimelineMenuAction.invoke), keyEquivalent: "")
            item.target = target
            item.representedObject = target
            menu.addItem(item)
            return item
        }
    }
}

private final class TimelineMenuAction: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invoke() { action() }
}

private final class TimelineCollectionItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("TimelineCollectionItem")
    let button = TimelineCollectionButton(frame: .zero)
    override func loadView() {
        view = button
    }

    func configureEmpty(title: String) {
        button.configureEmpty(title: title)
    }
}

@MainActor
final class TimelineItemFocusRequest: ObservableObject {
    @Published private(set) var revision = 0
    private var pending = false
    private var isCurrent: () -> Bool = { true }
    func request(isCurrent: @escaping () -> Bool = { true }) {
        self.isCurrent = isCurrent
        pending = true
        revision += 1
    }
    func cancel() {
        pending = false
        isCurrent = { false }
    }
    func consume() -> Bool {
        guard pending else { return false }
        pending = false
        return isCurrent()
    }
}

/// One native button owns both native focus bindings. Observation only records
/// identity; focus is written solely for an explicit navigation or focus-return request.
struct TimelineNativeButton: View {
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    let model: TimelineCollectionItemModel?
    let emptyTitle: String
    let owner: UUID
    let nativeFocus: TimelineNativeFocus?
    @ObservedObject var focusRequest: TimelineItemFocusRequest
    let activate: (TimelineElementSelection) -> Void
    let keyboardFocus: (TimelineElementSelection) -> Void
    let menu: (TimelineElementSelection) -> NSMenu
    var toggleSelection: (UUID) -> Void = { _ in }
    let showMenu: (TimelineElementSelection) -> Bool
    @AccessibilityFocusState(for: .voiceOver) private var voiceOverFocused: Bool
    @FocusState private var keyboardFocused: Bool

    var body: some View {
        if let model {
            Button { activate(model.selection) } label: {
                HStack {
                    if model.sourceMissing { Image(systemName: "exclamationmark.triangle.fill") }
                    VStack(alignment: .leading) {
                        Text(model.title)
                            .editorFont(.body, weight: model.isSelected || model.isActionTarget ? .semibold : .regular)
                            .lineLimit(2)
                        if let subtitle = model.subtitle {
                            Text(subtitle)
                                .editorFont(.caption1)
                                .foregroundStyle(EditorTheme.secondaryText)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .editorAppearance()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(model.isSelected ? EditorTheme.selection(for: accentChoice) : EditorTheme.raisedSurface,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(model.isSelected || model.isPickedUp || model.isTransition || model.isActionTarget
                        ? EditorTheme.accent(for: accentChoice) : EditorTheme.separator,
                        lineWidth: model.isSelected || model.isPickedUp ? 3 : (model.isTransition || model.isActionTarget ? 2 : 1))
                    .allowsHitTesting(false)
            }
            .accessibilityLabel(model.title + (model.sourceMissing ? ", Source Missing" : ""))
            .accessibilityAddTraits(model.selectionTrait)
            .accessibilityValue(model.accessibilityValue)
            .accessibilityHint(model.accessibilityHint)
            .accessibilityIdentifier(identifier(model.selection))
            .accessibilityFocused($voiceOverFocused)
            .focused($keyboardFocused)
            .contextMenu { TimelineNativeMenu(items: menu(model.selection).items) }
            .accessibilityActions {
				if case .caption(let id) = model.selection, !model.isDescription {
					Button(model.selectionActionTitle) { toggleSelection(id) }
				}
                if case .clip(let id) = model.selection {
                    Button(model.selectionActionTitle) { toggleSelection(id) }
                }
            }
            .accessibilityAction(.showMenu) {
                TimelineFocusDiagnostics.record("ax-show-menu-enter target=\(model.selection) \(TimelineFocusDiagnostics.windowState(NSApp.keyWindow))")
                let handled = showMenu(model.selection)
                TimelineFocusDiagnostics.record("ax-show-menu-return target=\(model.selection) handled=\(handled)")
            }
            .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .control else { return .ignored }
                return showMenu(model.selection) ? .handled : .ignored
            }
            .onChange(of: voiceOverFocused, initial: true) { _, focused in
                nativeFocus?.record(model.selection, owner: owner, focused: focused, voiceOver: true)
            }
            .onChange(of: keyboardFocused, initial: true) { _, focused in
                nativeFocus?.record(model.selection, owner: owner, focused: focused, voiceOver: false)
                if focused, !NSWorkspace.shared.isVoiceOverEnabled { keyboardFocus(model.selection) }
            }
            .onChange(of: model.selection) { _, selection in
                // Reuse changes content, not the native button's identity or focus.
                nativeFocus?.record(selection, owner: owner, focused: voiceOverFocused, voiceOver: true)
                nativeFocus?.record(selection, owner: owner, focused: keyboardFocused, voiceOver: false)
                if keyboardFocused, !NSWorkspace.shared.isVoiceOverEnabled { keyboardFocus(selection) }
            }
            .onChange(of: focusRequest.revision) { _, _ in
                if focusRequest.consume() {
                    TimelineFocusDiagnostics.record("consume-change target=\(model.selection) owner=\(owner) keyboardBefore=\(keyboardFocused) voiceOverBefore=\(voiceOverFocused)")
                    keyboardFocused = true
                }
            }
            .onAppear {
                TimelineFocusDiagnostics.record("button-appear target=\(model.selection) owner=\(owner) keyboard=\(keyboardFocused) voiceOver=\(voiceOverFocused)")
                if focusRequest.consume() {
                    TimelineFocusDiagnostics.record("consume-appear target=\(model.selection) owner=\(owner)")
                    keyboardFocused = true
                }
            }
            .onDisappear {
                TimelineFocusDiagnostics.record("button-disappear target=\(model.selection) owner=\(owner)")
                nativeFocus?.remove(owner: owner, selection: model.selection)
            }
        } else {
            Button(emptyTitle) {}.disabled(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func identifier(_ selection: TimelineElementSelection) -> String {
        switch selection {
        case .clip(let id): TimelineElementAccessibilityIdentifier.clip(id)
        case .transition(let id): TimelineElementAccessibilityIdentifier.transition(id)
        case .marker(let id): "trimato.timeline.marker.\(id.uuidString)"
        case .caption(let id): TimelineElementAccessibilityIdentifier.caption(id)
        }
    }
}

/// Both the native accessibility context menu and Control-Enter use the same
/// menu definitions and actions, with an explicit item identity.
private struct TimelineNativeMenu: View {
    let items: [NSMenuItem]
    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            if item.isSeparatorItem {
                Divider()
            } else if let submenu = item.submenu {
                Menu(item.title) { AnyView(TimelineNativeMenu(items: submenu.items)) }
                    .disabled(!item.isEnabled)
            } else {
                Button(item.title) {
                    if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
                }
                .disabled(!item.isEnabled)
            }
        }
    }
}

final class TimelineCollectionButton: NSHostingView<AnyView> {
    static func item(at point: NSPoint, in view: NSView) -> TimelineCollectionButton? {
        guard !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let item = view as? TimelineCollectionButton,
           item.selection != nil, item.convert(item.visibleRect, to: nil).contains(point) {
            return item
        }
        for child in view.subviews {
            if let item = item(at: point, in: child) { return item }
        }
        return nil
    }

    private let focusRequest = TimelineItemFocusRequest()
    private let owner = UUID()
    private var nativeFocus: TimelineNativeFocus?
    private(set) var selection: TimelineElementSelection?
    private var menuProvider: ((TimelineElementSelection) -> NSMenu)?

    init(frame: NSRect) {
        super.init(rootView: AnyView(EmptyView()))
        self.frame = frame
        sizingOptions = []
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    required init(rootView: AnyView) { super.init(rootView: rootView) }

    func configure(model: TimelineCollectionItemModel, toggleSelection: @escaping (UUID) -> Void = { _ in }, nativeFocus: TimelineNativeFocus?,
                   activate: @escaping (TimelineElementSelection) -> Void,
                   focus: @escaping (TimelineElementSelection) -> Void,
                   menu: @escaping (TimelineElementSelection) -> NSMenu) {
        if selection != model.selection {
            TimelineFocusDiagnostics.record("host-reuse previous=\(String(describing: selection)) next=\(model.selection) owner=\(owner)")
            self.nativeFocus?.remove(owner: owner)
            focusRequest.cancel()
        }
        selection = model.selection
        self.nativeFocus = nativeFocus
        menuProvider = menu
        rootView = AnyView(TimelineNativeButton(model: model, emptyTitle: "", owner: owner,
            nativeFocus: nativeFocus, focusRequest: focusRequest,
            activate: activate, keyboardFocus: focus, menu: menu, toggleSelection: toggleSelection,
            showMenu: { [weak self] target in self?.showClipMenu(for: target) ?? false }))
    }

    func configureEmpty(title: String) {
        nativeFocus?.remove(owner: owner)
        focusRequest.cancel()
        selection = nil
        menuProvider = nil
        rootView = AnyView(TimelineNativeButton(model: nil, emptyTitle: title, owner: owner,
            nativeFocus: nativeFocus, focusRequest: focusRequest, activate: { _ in },
            keyboardFocus: { _ in }, menu: { _ in NSMenu() }, showMenu: { _ in false }))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let selection else { return nil }
        return menuProvider?(selection)
    }

    func restoreFocus(isCurrent: @escaping () -> Bool = { true }) {
        TimelineFocusDiagnostics.record("host-restore target=\(String(describing: selection)) owner=\(owner) attached=\(superview != nil) \(TimelineFocusDiagnostics.windowState(window))")
        focusRequest.request(isCurrent: isCurrent)
    }

    @discardableResult
    func showClipMenu(for expectedSelection: TimelineElementSelection? = nil,
                      present: (NSMenu, NSView) -> Void = { menu, view in
        _ = menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: view.bounds.maxY), in: view)
    }) -> Bool {
        guard let selection, expectedSelection == nil || expectedSelection == selection,
              window != nil, let menu = menuProvider?(selection), !menu.items.isEmpty else { return false }
        TimelineFocusDiagnostics.record("menu-present target=\(selection) itemCount=\(menu.items.count)")
        present(menu, self)
        return true
    }
}

private final class TimelineCollectionView: NSCollectionView {
    static func showContextMenu(for target: TimelineElementSelection, in view: NSView) -> Bool {
        if let button = view as? TimelineCollectionButton, button.selection == target {
            return button.showClipMenu()
        }
        for child in view.subviews where !child.isHidden {
            if showContextMenu(for: target, in: child) { return true }
        }
        return false
    }

    var contextMenuProvider: ((TimelineElementSelection?) -> NSMenu?)?
    var nativeFocus: TimelineNativeFocus?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let path = indexPathForItem(at: point), let item = item(at: path) as? TimelineCollectionItem,
              let target = item.button.selection else { return nil }
        return contextMenuProvider?(target)
    }

    override func keyDown(with event: NSEvent) {
        guard NativeContextMenuShortcut.matches(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        ) else {
            super.keyDown(with: event)
            return
        }
        let voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        let handled = TimelineContextMenuRouting.present(voiceOver: voiceOver,
            accessibilityFocus: voiceOver ? nativeFocus?.voiceOverSelection : nil,
            keyboardFocus: nil) { target in
                if voiceOver {
                    guard let target, let content = window?.contentView else { return false }
                    return Self.showContextMenu(for: target, in: content)
                }
                guard let menu = contextMenuProvider?(target) else { return false }
                _ = menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bounds.maxY), in: self)
                return true
            }
        if !handled { super.keyDown(with: event) }
    }
}

@MainActor
enum TimelineAccessibilityFocus {
    // Resolves a supplied keyboard responder for legacy routing checks only.
    // This is not a source of VoiceOver cursor identity.
    static func selection(from focused: NSObject?) -> TimelineElementSelection? {
        let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
        let parentSelector = NSSelectorFromString("accessibilityParent")
        var element: NSObject? = focused
        for _ in 0..<12 {
            guard let current = element else { return nil }
            // AppKit can report the native button cell as focused. Its owning
            // button carries the clip identifier; the cell's accessibility
            // parent can skip that button and lead straight to the collection.
            if let cell = current as? NSCell, let control = cell.controlView {
                element = control
                continue
            }
            if current.responds(to: identifierSelector),
               let identifier = current.value(forKey: "accessibilityIdentifier") as? String,
               let selection = TimelineElementAccessibilityIdentifier.selection(from: identifier) {
                return selection
            }
            guard current.responds(to: parentSelector),
                  let parent = current.value(forKey: "accessibilityParent") as? NSObject,
                  parent !== current else { return nil }
            element = parent
        }
        return nil
    }
}
