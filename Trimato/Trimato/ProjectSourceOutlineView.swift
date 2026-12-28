import AppKit
import SwiftUI

nonisolated enum ProjectSourcePasteFocus {
    static func firstImportedAssetID(
        existingAssetIDs: Set<UUID>,
        assets: [MediaAssetRecord]
    ) -> UUID? {
        assets.first { !existingAssetIDs.contains($0.id) }?.id
    }
}

struct ProjectSourceOutlineView: View {
    @ObservedObject var controller: ProjectController
    @Binding var selection: ProjectSourceItemID?
    let openClipEditor: (EditorSelection) -> Void
    let requestNewFolder: () -> Void
    let requestRenameFolder: (UUID) -> Void
    let requestDeleteAsset: (UUID) -> Void
    let requestNewTrack: (UUID, NewTrackSourceKind) -> Void
    let focusRequest: ProjectSourceFocusRequest

    var body: some View {
        ProjectSourceNativeOutline(
            controller: controller,
            hierarchy: ProjectSourceItem.hierarchy(for: controller.project),
            selection: $selection,
            focusRequest: focusRequest,
            openClipEditor: openClipEditor,
            requestNewFolder: requestNewFolder,
            requestRenameFolder: requestRenameFolder,
            requestDeleteAsset: requestDeleteAsset,
            requestNewTrack: requestNewTrack,
            importFiles: importFiles,
            selectionChanged: synchronizeControllerSelection
        )
        .onChange(of: selection) { _, selectedItem in
            synchronizeControllerSelection(selectedItem)
        }
    }

    private func synchronizeControllerSelection(_ item: ProjectSourceItemID?) {
        switch item {
        case .asset(let id):
			if controller.project.captionSource(id) != nil {
				if controller.selection != .project { controller.selection = .project }
				controller.setProjectInfoTarget(.selection(.project))
				return
			}
            if controller.selection != .asset(id) { controller.selection = .asset(id) }
            controller.setProjectInfoTarget(.selection(.asset(id)))
        case .project, .timeline, .clips:
            if controller.selection != .project { controller.selection = .project }
            controller.setProjectInfoTarget(.selection(.project))
        case .folder(let id):
            controller.setProjectInfoTarget(.folder(id))
        case .generators, .none:
            break
        }
    }

    @discardableResult
    private func importFiles(_ urls: [URL], into folderID: UUID?) -> Bool {
        guard !urls.isEmpty, !controller.isImporting,
              !controller.mediaFiles.isBusy, !controller.isRelinkingMedia else { return false }
        controller.beginProjectSourceImportFocus(returningTo: selection)
        controller.importFiles(at: urls, into: folderID)
        return true
    }
}

private struct ProjectSourceNativeOutline: NSViewRepresentable {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    let controller: ProjectController
    let hierarchy: ProjectSourceItem
    @Binding var selection: ProjectSourceItemID?
    let focusRequest: ProjectSourceFocusRequest
    let openClipEditor: (EditorSelection) -> Void
    let requestNewFolder: () -> Void
    let requestRenameFolder: (UUID) -> Void
    let requestDeleteAsset: (UUID) -> Void
    let requestNewTrack: (UUID, NewTrackSourceKind) -> Void
    let importFiles: ([URL], UUID?) -> Bool
    let selectionChanged: (ProjectSourceItemID?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = ProjectSourceAppKitOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ProjectSourceName"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.style = .sourceList
        outline.rowSizeStyle = .custom
        outline.rowHeight = 24 * textSize.scale
        outline.allowsMultipleSelection = false
        outline.allowsEmptySelection = false
        outline.autosaveExpandedItems = false
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.openSelectedItem)
        outline.setAccessibilityLabel("Project Source")
        outline.setAccessibilityIdentifier("trimato.project-source.outline")
        outline.registerForDraggedTypes([.fileURL])

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.outlineView = outline
        outline.owner = context.coordinator
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        weak var outlineView: ProjectSourceAppKitOutlineView?
        private var source: ProjectSourceNativeOutline?
        private var root: ProjectSourceNode?
        private var nodes: [ProjectSourceItemID: ProjectSourceNode] = [:]
        private var snapshot: ProjectSourceItem?
        private var expandedIDs: Set<ProjectSourceItemID> = []
        private var handledFocusRevision = 0
        private var pendingFocusRequest: ProjectSourceFocusRequest?
        private var focusTask: Task<Void, Never>?
        private var isUpdating = false
        private let cellIdentifier = NSUserInterfaceItemIdentifier("ProjectSourceCell")
        private let assetButtonIdentifier = NSUserInterfaceItemIdentifier("ProjectSourceAssetButton")

        func update(from source: ProjectSourceNativeOutline) {
            self.source = source
            guard let outlineView else { return }
            let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * source.textSize.scale)
            if outlineView.rowHeight != 24 * source.textSize.scale {
                outlineView.rowHeight = 24 * source.textSize.scale
            }
            for row in 0..<outlineView.numberOfRows {
                let view = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false)
                (view as? NSButton)?.font = font
                (view as? NSTableCellView)?.textField?.font = font
                if let node = outlineView.item(atRow: row) as? ProjectSourceNode,
                   case .asset(let id) = node.id,
                   let button = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ProjectSourceAssetButton {
					button.updateStatus(source.controller, id: id)
                }
            }
            if snapshot != source.hierarchy {
                let priorIDs = Set(nodes.keys)
                var activeIDs: Set<ProjectSourceItemID> = []
                root = updateNode(from: source.hierarchy, activeIDs: &activeIDs)
                nodes = nodes.filter { activeIDs.contains($0.key) }

                if snapshot == nil {
                    expandedIDs = source.hierarchy.defaultExpandedIDs
                } else {
                    let addedIDs = activeIDs.subtracting(priorIDs)
                    expandedIDs.formUnion(addedIDs.filter {
                        source.hierarchy.item(withID: $0)?.isExpandable == true
                    })
                    expandedIDs.formIntersection(activeIDs)
                }
                snapshot = source.hierarchy

                isUpdating = true
                outlineView.reloadData()
                restoreExpansion()
                restoreSelection(source.selection)
                isUpdating = false
            } else if selectedID != source.selection {
                restoreSelection(source.selection)
            }

            captureFocusRequests(from: source)
            schedulePendingFocus()
        }

        private func updateNode(
            from item: ProjectSourceItem,
            activeIDs: inout Set<ProjectSourceItemID>
        ) -> ProjectSourceNode {
            activeIDs.insert(item.id)
            let node = nodes[item.id] ?? ProjectSourceNode(id: item.id, name: item.name)
            nodes[item.id] = node
            node.name = item.name
            node.children = item.children.map { updateNode(from: $0, activeIDs: &activeIDs) }
            return node
        }

        private func captureFocusRequests(from source: ProjectSourceNativeOutline) {
            if source.focusRequest.revision > handledFocusRevision,
               source.focusRequest.revision != pendingFocusRequest?.revision,
               source.focusRequest.target != nil {
                pendingFocusRequest = source.focusRequest
            }

        }

        private func schedulePendingFocus() {
            guard focusTask == nil,
                  pendingFocusRequest != nil || source?.controller.openingEntry.pendingTarget == .projectSource else { return }
            focusTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !Task.isCancelled else { return }
                let didFocus = self.focusNextPendingRequest()
                self.enterPreparedProjectIfNeeded()
                self.focusTask = nil
                if didFocus,
                   self.pendingFocusRequest != nil {
                    self.schedulePendingFocus()
                }
            }
        }

        private func enterPreparedProjectIfNeeded() {
            guard let source, source.controller.openingEntry.pendingTarget == .projectSource,
                  source.controller.canEnterInitialWorkspace,
                  let outlineView, let window = outlineView.window,
                  window === source.controller.projectSaveCoordinator?.attachedWindow,
                  window.isVisible, window.isKeyWindow,
                  let selected = source.selection, let node = nodes[selected],
                  outlineView.row(forItem: node) >= 0,
                  outlineView.acceptsFirstResponder else { return }
            // The source hierarchy and selection were installed synchronously by
            // updateNSView. This task runs afterward, also retriggered by native
            // attachment/key/sheet/layout events if the destination was not ready.
            guard window.makeFirstResponder(outlineView) else { return }
            source.controller.confirmInitialWorkspaceEntry(.projectSource,
                isKeyboardDestination: window.firstResponder === outlineView)
        }

        func projectSourceWindowDidBecomeKey() {
            schedulePendingFocus()
        }

        @discardableResult
        private func focusNextPendingRequest() -> Bool {
			if let request = pendingFocusRequest, let snapshot, let source,
			   focus(request.destination(in: snapshot, projectID: source.controller.project.id)) {
                handledFocusRevision = request.revision
                pendingFocusRequest = nil
                return true
            }
            return false
        }

        private var selectedID: ProjectSourceItemID? {
            guard let outlineView, outlineView.selectedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.selectedRow) as? ProjectSourceNode else { return nil }
            return node.id
        }

        private func restoreExpansion() {
            guard let root else { return }
            restoreExpansion(of: root)
        }

        private func restoreExpansion(of node: ProjectSourceNode) {
            guard let outlineView else { return }
            if expandedIDs.contains(node.id) { outlineView.expandItem(node) }
            for child in node.children { restoreExpansion(of: child) }
        }

        private func restoreSelection(_ id: ProjectSourceItemID?) {
            guard let outlineView, let id, let node = nodes[id] else { return }
            expandAncestors(of: id)
            let row = outlineView.row(forItem: node)
            guard row >= 0 else { return }
            let wasUpdating = isUpdating
            isUpdating = true
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            isUpdating = wasUpdating
        }

        @discardableResult
        private func focus(_ id: ProjectSourceItemID?) -> Bool {
            guard let outlineView, let id,
                  let window = outlineView.window, window.isKeyWindow,
                  window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            restoreSelection(id)
            let row = nodes[id].map(outlineView.row(forItem:)) ?? -1
            guard row >= 0 else { return false }
            outlineView.scrollRowToVisible(row)
            outlineView.layoutSubtreeIfNeeded()

            let focusedElement: NSView
            if case .asset = id,
               let button = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? ProjectSourceAssetButton {
                guard button.acceptsFirstResponder,
                      window.makeFirstResponder(button), window.firstResponder === button else { return false }
                focusedElement = button
            } else {
                guard outlineView.acceptsFirstResponder,
                      window.makeFirstResponder(outlineView), window.firstResponder === outlineView else { return false }
                focusedElement = outlineView
            }
            source?.selection = id
            source?.selectionChanged(id)
            NSAccessibility.post(element: outlineView, notification: .selectedRowsChanged)
            focusedElement.setAccessibilityFocused(true)
            NSAccessibility.post(element: focusedElement, notification: .focusedUIElementChanged)
			source?.controller.finishCaptionAnnouncement()
            return true
        }

        private func expandAncestors(of id: ProjectSourceItemID) {
            guard let source, let outlineView else { return }
            for ancestorID in source.hierarchy.ancestorIDs(of: id) {
                guard let node = nodes[ancestorID] else { continue }
                expandedIDs.insert(ancestorID)
                outlineView.expandItem(node)
            }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if let node = item as? ProjectSourceNode { return node.children.count }
            return root == nil ? 0 : 1
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let node = item as? ProjectSourceNode { return node.children[index] }
            return root!
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? ProjectSourceNode)?.isExpandable == true
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            viewFor tableColumn: NSTableColumn?,
            item: Any
        ) -> NSView? {
            guard let node = item as? ProjectSourceNode else { return nil }
            if case .asset(let assetID) = node.id {
                let button: ProjectSourceAssetButton
                if let reusable = outlineView.makeView(
                    withIdentifier: assetButtonIdentifier,
                    owner: self
                ) as? ProjectSourceAssetButton {
                    button = reusable
                } else {
                    button = ProjectSourceAssetButton()
                    button.identifier = assetButtonIdentifier
                }
                button.configure(
                    assetID: assetID,
                    title: node.name,
					kind: source?.controller.project.captionSource(assetID) != nil ? .caption : (source?.controller.project.asset(id: assetID)?.mediaKind ?? .audio),
					controller: source?.controller,
                    owner: self,
                    accessibilityIdentifier: accessibilityIdentifier(for: node.id)
                )
                button.font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * (source?.textSize.scale ?? 1))
                return button
            }
            let cell: NSTableCellView
            if let reusable = outlineView.makeView(withIdentifier: cellIdentifier, owner: self) as? NSTableCellView {
                cell = reusable
            } else {
                cell = NSTableCellView()
                cell.identifier = cellIdentifier
                let label = NSTextField(labelWithString: "")
                label.translatesAutoresizingMaskIntoConstraints = false
                label.lineBreakMode = .byTruncatingTail
                cell.textField = label
                cell.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            cell.textField?.stringValue = node.name
            cell.textField?.font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * (source?.textSize.scale ?? 1))
            cell.setAccessibilityLabel(node.isExpandable ? node.name : nil)
            cell.setAccessibilityIdentifier(accessibilityIdentifier(for: node.id))
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let id = selectedID else { return }
            setSelection(id)
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? ProjectSourceNode else { return }
            expandedIDs.insert(node.id)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? ProjectSourceNode else { return }
            expandedIDs.remove(node.id)
        }

        @objc func openSelectedItem() {
            guard case .asset(let id) = selectedID else { return }
            activateAsset(id)
        }

        func selectAsset(_ id: UUID) {
            guard let outlineView, let node = nodes[.asset(id)] else { return }
            let row = outlineView.row(forItem: node)
            guard row >= 0 else { return }
            let wasUpdating = isUpdating
            isUpdating = true
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            isUpdating = wasUpdating
            setSelection(.asset(id))
        }

        func activateAsset(_ id: UUID) {
            selectAsset(id)
			if let controller = source?.controller, controller.project.captionSource(id) != nil {
				controller.activateCaptionSource(id)
				return
			}
            source?.openClipEditor(.asset(id))
        }

        func deleteSelectedItem() {
            guard case .asset(let id) = selectedID else { return }
            setSelection(.asset(id))
			if let controller = source?.controller, controller.project.captionSource(id) != nil {
				controller.removeCaptionSource(id)
				return
			}
            source?.requestDeleteAsset(id)
        }

        func pasteFiles(_ urls: [URL]) {
            guard let source, !urls.isEmpty else { return }
            _ = source.importFiles(urls, destinationFolderID(for: selectedID))
        }

        func menu(for id: ProjectSourceItemID) -> NSMenu? {
            guard let source else { return nil }
            setSelection(id)
            let menu = NSMenu()
            switch id {
            case .project:
                add("Import Files…", to: menu) { source.controller.importFiles() }
                add("New Folder", to: menu, action: source.requestNewFolder)
            case .folder(let folderID):
                add("Import Clips into Folder…", to: menu) { source.controller.importFiles(into: folderID) }
                add("Rename Folder…", to: menu) { source.requestRenameFolder(folderID) }
                menu.addItem(.separator())
                add("Remove Folder", to: menu) { source.controller.removeFolder(folderID) }
            case .asset(let assetID):
				let controller = source.controller
				func addFinderCommand() {
					if controller.canShowInFinder(assetID) {
						add("Show in Finder", to: menu) { controller.showInFinder(assetID) }
					}
				}
				if let caption = source.controller.project.captionSource(assetID) {
					add(caption.actionTitle, to: menu) { controller.activateCaptionSource(assetID) }
					addFinderCommand()
					if caption.trackID != nil {
						add("Detach from Source", to: menu) { controller.detachCaptionSource(assetID) }
					}
					add("Relink Caption File…", to: menu) { controller.relinkCaptionSource(assetID) }
					add("Remove Caption File", to: menu) { controller.removeCaptionSource(assetID) }
					return menu
				}
                guard let asset = source.controller.project.asset(id: assetID) else { return nil }
                add("Open Cutting Board", to: menu) { source.openClipEditor(.asset(assetID)) }
				addFinderCommand()
                menu.addItem(.separator())
                for placement in PlacementAction.allCases {
                    add(placement.title, to: menu) {
                        source.controller.place(placement, editing: .asset(assetID), segments: asset.sourceEdit)
                    }
                }
                menu.addItem(.separator())
                for placement in trackPlacementActions {
                    let submenu = NSMenu(title: "\(placement.title) to Track")
                    let tracks = compatibleTracks(for: asset)
                    for track in tracks {
                        add(track.name, to: submenu) {
                            guard let clipID = source.controller.place(
                                placement,
                                editing: .asset(assetID),
                                segments: asset.sourceEdit,
                                onTrack: track.id
                            ) else { return }
                            source.controller.requestTimelineFocusRestore(to: .clip(clipID))
                        }
                    }
                    let item = NSMenuItem(title: "\(placement.title) to Track", action: nil, keyEquivalent: "")
                    item.submenu = submenu
                    item.isEnabled = !tracks.isEmpty
                    menu.addItem(item)
                }
                menu.addItem(.separator())
                for kind in NewTrackSourceKind.availableKinds(hasVideo: asset.hasVideo, hasAudio: asset.hasAudio) {
                    add(kind.commandTitle, to: menu) { source.requestNewTrack(assetID, kind) }
                }
                if asset.generator == nil {
                    menu.addItem(.separator())
                    let folderMenu = NSMenu(title: "Move Clip")
                    add("Project Root", to: folderMenu) { source.controller.moveAsset(assetID, toFolder: nil) }
                    for folder in source.controller.project.folders {
                        add(folder.name, to: folderMenu) {
                            source.controller.moveAsset(assetID, toFolder: folder.id)
                        }
                    }
                    let folderItem = NSMenuItem(title: "Move Clip", action: nil, keyEquivalent: "")
                    folderItem.submenu = folderMenu
                    menu.addItem(folderItem)
					if asset.usesExternalMedia {
						add("Relink Media…", to: menu) {
							source.controller.selection = .asset(assetID)
							source.controller.relinkSelectedAsset()
						}
					}
                }
                menu.addItem(.separator())
                add("Delete Media", to: menu) { source.requestDeleteAsset(assetID) }
            case .timeline, .clips, .generators:
                return nil
            }
            return menu
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            validateDrop info: NSDraggingInfo,
            proposedItem item: Any?,
            proposedChildIndex index: Int
        ) -> NSDragOperation {
            fileURLs(from: info.draggingPasteboard).isEmpty ? [] : .copy
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            acceptDrop info: NSDraggingInfo,
            item: Any?,
            childIndex index: Int
        ) -> Bool {
            guard let source else { return false }
            let urls = fileURLs(from: info.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            let id = (item as? ProjectSourceNode)?.id
            return source.importFiles(urls, destinationFolderID(for: id))
        }

        private func setSelection(_ id: ProjectSourceItemID) {
            guard let source else { return }
            if source.selection != id { source.$selection.wrappedValue = id }
            source.selectionChanged(id)
        }

        private func destinationFolderID(for id: ProjectSourceItemID?) -> UUID? {
            guard let source else { return nil }
            switch id {
            case .folder(let folderID): return folderID
            case .asset(let assetID):
                return source.controller.project.folders.first { $0.assetIDs.contains(assetID) }?.id
            default: return nil
            }
        }

        private var trackPlacementActions: [PlacementAction] {
            [.append, .insert, .replaceRemainder]
        }

        private func compatibleTracks(for asset: MediaAssetRecord) -> [TimelineTrack] {
            guard let source else { return [] }
            return source.controller.project.orderedTimelineTracks.filter { track in
                (track.kind == .video && asset.hasVideo) || (track.kind == .audio && asset.hasAudio)
            }
        }

        private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
            let values = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [NSURL] ?? []
            return values.compactMap { $0 as URL }
        }

        private func accessibilityIdentifier(for id: ProjectSourceItemID) -> String {
            switch id {
            case .project(let value): "trimato.project-source.project.\(value.uuidString)"
            case .timeline(let value): "trimato.project-source.timeline.\(value.uuidString)"
            case .clips(let value): "trimato.project-source.clips.\(value.uuidString)"
            case .generators(let value): "trimato.project-source.generators.\(value.uuidString)"
            case .folder(let value): "trimato.project-source.folder.\(value.uuidString)"
            case .asset(let value): "trimato.project-source.asset.\(value.uuidString)"
            }
        }

        @discardableResult
        private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) -> NSMenuItem {
            let target = ProjectSourceMenuAction(action)
            let item = NSMenuItem(
                title: title,
                action: #selector(ProjectSourceMenuAction.invoke),
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = target
            menu.addItem(item)
            return item
        }
    }
}

private final class ProjectSourceNode: NSObject {
    let id: ProjectSourceItemID
    var name: String
    var children: [ProjectSourceNode] = []

    init(id: ProjectSourceItemID, name: String) {
        self.id = id
        self.name = name
    }

    var isExpandable: Bool {
        switch id {
        case .project, .clips, .generators, .folder: true
        case .timeline, .asset: false
        }
    }
}

private final class ProjectSourceAppKitOutlineView: NSOutlineView {
    weak var owner: ProjectSourceNativeOutline.Coordinator?
    private var windowObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.owner?.projectSourceWindowDidBecomeKey() }
            })
        }
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.owner?.projectSourceWindowDidBecomeKey() }
        })
        owner?.projectSourceWindowDidBecomeKey()
    }

    override func layout() {
        super.layout()
        owner?.projectSourceWindowDidBecomeKey()
    }

    deinit { windowObservers.forEach(NotificationCenter.default.removeObserver) }

    override func keyDown(with event: NSEvent) {
        if NativeContextMenuShortcut.matches(keyCode: event.keyCode, modifiers: event.modifierFlags),
           selectedRow >= 0,
           let node = item(atRow: selectedRow) as? ProjectSourceNode,
           let menu = owner?.menu(for: node.id) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        switch event.keyCode {
        case 36, 76:
            if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                owner?.openSelectedItem()
            } else {
                super.keyDown(with: event)
            }
        case 51, 117:
            owner?.deleteSelectedItem()
        default:
            super.keyDown(with: event)
        }
    }

    @objc func paste(_ sender: Any?) {
        let values = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [NSURL] ?? []
        let urls = values.compactMap { $0 as URL }
        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }
        owner?.pasteFiles(urls)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        if clickedRow >= 0 {
            selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
        }
        guard selectedRow >= 0, let node = item(atRow: selectedRow) as? ProjectSourceNode else {
            return super.menu(for: event)
        }
        return owner?.menu(for: node.id)
    }
}

private final class ProjectSourceAssetButton: NSButton {
    private var baseTitle = ""
    private var sourceMissing = false
    private var mediaKind = ProjectMediaKind.audio
    private var renderedKind: ProjectMediaKind?
	func updateStatus(_ controller: ProjectController?, id: UUID) {
		let missing = controller?.mediaFiles.missingIDs.contains(id) == true || controller?.missingCaptionSources.contains(id) == true
		var label = baseTitle
		if missing { label += ", Source Missing" }
		else if controller?.invalidCaptionSources.contains(id) == true { label += ", Caption Updates Paused" }
		else if mediaKind == .caption && controller?.project.captionSource(id)?.conflicts.isEmpty == false {
			label += ", Review Caption Changes"
		}
        guard title != label || sourceMissing != missing || renderedKind != mediaKind else { return }
        renderedKind = mediaKind

        sourceMissing = missing
        title = label
        image = NSImage(systemSymbolName: missing ? "exclamationmark.triangle.fill" : mediaKind.symbol, accessibilityDescription: nil)
        setAccessibilityValue(mediaKind.rawValue)
        cell?.setAccessibilityValue(mediaKind.rawValue)
        imagePosition = .imageLeading
    }
    private var assetID: UUID?
    private weak var owner: ProjectSourceNativeOutline.Coordinator?

    init() {
        super.init(frame: .zero)
        isBordered = false
        alignment = .left
        lineBreakMode = .byTruncatingTail
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(pressed)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        assetID: UUID,
        title: String,
        kind: ProjectMediaKind,
		controller: ProjectController?,
        owner: ProjectSourceNativeOutline.Coordinator,
        accessibilityIdentifier: String
    ) {
        self.assetID = assetID
        self.baseTitle = title
        self.mediaKind = kind
		updateStatus(controller, id: assetID)
        self.owner = owner
        setAccessibilityLabel(nil)
        setAccessibilityIdentifier(accessibilityIdentifier)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, let assetID { owner?.selectAsset(assetID) }
        return accepted
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let assetID else { return super.menu(for: event) }
        owner?.selectAsset(assetID)
        return owner?.menu(for: .asset(assetID))
    }

    override func keyDown(with event: NSEvent) {
        guard NativeContextMenuShortcut.matches(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        ), let menu = menu(for: event) else {
            super.keyDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func pressed() {
        guard let assetID else { return }
        owner?.activateAsset(assetID)
    }
}

private final class ProjectSourceMenuAction: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invoke() { action() }
}
