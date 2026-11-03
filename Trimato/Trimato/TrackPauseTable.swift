import AppKit
import SwiftUI

/// Native table buttons open a separate time editor without changing the cell hierarchy.
struct TrackPauseTable: NSViewRepresentable {
    let drafts: [TrackPauseDraft]
    let frames: Bool
    let previewEnabled: Bool
    let changed: (TrackPauseDraft) -> Void
    let audition: (Int) -> Void
    let editTime: (TrackPauseTimeRequest) -> Void
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.setAccessibilityLabel("Detected Pauses")
        table.setAccessibilityIdentifier("trimato.silence.pauses")
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for (id, title, width) in [("trim", "Trim", 140.0), ("in", "In", 180.0),
                                    ("out", "Out", 180.0), ("preview", "", 170.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = width
            table.addTableColumn(column)
        }
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        context.coordinator.update(from: self, table: table, scale: textSize.scale)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(from: self, table: table, scale: textSize.scale)
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var drafts: [TrackPauseDraft] = []
        private var changed: ((TrackPauseDraft) -> Void)?
        private var audition: ((Int) -> Void)?
        private var previewEnabled = true
        private var editTime: ((TrackPauseTimeRequest) -> Void)?
        private var font = NSFont.preferredFont(forTextStyle: .body)

        func update(from source: TrackPauseTable, table: NSTableView, scale: CGFloat) {
            let differentRows = drafts.map(\.id) != source.drafts.map(\.id)
            drafts = source.drafts
            changed = source.changed
            audition = source.audition
            editTime = source.editTime
            previewEnabled = source.previewEnabled
            font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * scale)
            let rowHeight = max(34, ceil(font.ascender - font.descender) + 16)
            if table.rowHeight != rowHeight { table.rowHeight = rowHeight }
            let inTitle = source.frames ? "In (Frames)" : "In (Timecode)"
            let outTitle = source.frames ? "Out (Frames)" : "Out (Timecode)"
            if table.tableColumns[1].title != inTitle { table.tableColumns[1].title = inTitle }
            if table.tableColumns[2].title != outTitle { table.tableColumns[2].title = outTitle }
            if differentRows { table.reloadData() }
            else {
                // Do not reload rows during typing: that would replace the active field editor.
                for row in drafts.indices {
                    for column in table.tableColumns.indices {
                        if let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) {
                            configure(cell, column: table.tableColumns[column].identifier.rawValue, draft: drafts[row])
                        }
                    }
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { drafts.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard drafts.indices.contains(row), let column = tableColumn else { return nil }
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = column.identifier
                let control: NSControl
                switch column.identifier.rawValue {
                case "in", "out":
                    let button = NSButton(title: "", target: self, action: #selector(editTime(_:)))
                    button.bezelStyle = .rounded
                    button.identifier = column.identifier
                    control = button
                case "trim":
                    control = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
                default:
                    let button = NSButton(title: "", target: self, action: #selector(preview(_:)))
                    button.bezelStyle = .rounded
                    control = button
                }
                control.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(control)
                NSLayoutConstraint.activate([
                    control.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                    control.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                    control.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            configure(cell, column: column.identifier.rawValue, draft: drafts[row])
            return cell
        }

        private func configure(_ cell: NSView, column: String, draft: TrackPauseDraft) {
            if let button = cell.subviews.first as? NSButton {
                if button.tag != draft.id { button.tag = draft.id }
                if button.font != font { button.font = font }
                let title: String
                if column == "in" || column == "out" {
                    let value = column == "in" ? draft.inText : draft.outText
                    title = "Pause \(draft.id + 1), \(value)"
                    let identifier = "trimato.silence.pause.\(draft.id).\(column)"
                    if button.accessibilityIdentifier() != identifier {
                        button.setAccessibilityIdentifier(identifier)
                    }
                } else if column == "trim" {
                    title = "Trim pause \(draft.id + 1)"
                    let state: NSControl.StateValue = draft.included ? .on : .off
                    if button.state != state { button.state = state }
                } else {
                    title = "Preview Pause \(draft.id + 1)"
                    if button.isEnabled != previewEnabled { button.isEnabled = previewEnabled }
                }
                if button.title != title { button.title = title }
            }
        }

        @objc private func editTime(_ button: NSButton) {
            guard let draft = drafts.first(where: { $0.id == button.tag }) else { return }
            let isIn = button.identifier?.rawValue == "in"
            editTime?(TrackPauseTimeRequest(draftID: draft.id, isIn: isIn,
                value: isIn ? draft.inText : draft.outText,
                restoreFocus: { [weak button] in
                    guard let button, let window = button.window, window.attachedSheet == nil else { return }
                    window.makeFirstResponder(button)
                    button.cell?.setAccessibilityFocused(true)
                }))
        }

        @objc private func toggle(_ button: NSButton) {
            guard let index = drafts.firstIndex(where: { $0.id == button.tag }) else { return }
            drafts[index].included = button.state == .on
            changed?(drafts[index])
        }

        @objc private func preview(_ button: NSButton) { audition?(button.tag) }
    }
}
