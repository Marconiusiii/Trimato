import AppKit
import SwiftUI

/// Use native editable table cells so AppKit owns editing and accessibility semantics.
struct TrackPauseTable: NSViewRepresentable {
    let drafts: [TrackPauseDraft]
    let frames: Bool
    let previewEnabled: Bool
    let changed: (TrackPauseDraft) -> Void
    let audition: (Int) -> Void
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

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        private var drafts: [TrackPauseDraft] = []
        private var changed: ((TrackPauseDraft) -> Void)?
        private var audition: ((Int) -> Void)?
        private var previewEnabled = true
        private var font = NSFont.preferredFont(forTextStyle: .body)

        func update(from source: TrackPauseTable, table: NSTableView, scale: CGFloat) {
            let differentRows = drafts.map(\.id) != source.drafts.map(\.id)
            drafts = source.drafts
            changed = source.changed
            audition = source.audition
            previewEnabled = source.previewEnabled
            font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * scale)
            table.rowHeight = max(34, ceil(font.ascender - font.descender) + 16)
            table.tableColumns[1].title = source.frames ? "In (Frames)" : "In (Timecode)"
            table.tableColumns[2].title = source.frames ? "Out (Frames)" : "Out (Timecode)"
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
            // Let the editable control itself be the column view. NSTableCellView's
            // displayed-text outlet adds a separate cell presentation around the field.
            if column.identifier.rawValue == "in" || column.identifier.rawValue == "out" {
                let field = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTextField
                    ?? NSTextField(string: "")
                field.isEditable = true
                field.isSelectable = true
                field.isBezeled = true
                field.bezelStyle = .roundedBezel
                field.drawsBackground = true
                field.delegate = self
                field.identifier = column.identifier
                configure(field, column: column.identifier.rawValue, draft: drafts[row])
                return field
            }
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = column.identifier
                let control: NSControl
                switch column.identifier.rawValue {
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
            if let field = cell as? NSTextField {
                let value = column == "in" ? draft.inText : draft.outText
                if field.currentEditor() == nil, field.stringValue != value { field.stringValue = value }
                field.tag = draft.id
                field.font = font
                field.setAccessibilityLabel("Pause \(draft.id + 1) \(column == "in" ? "In" : "Out")")
                field.setAccessibilityIdentifier("trimato.silence.pause.\(draft.id).\(column)")
            } else if let button = cell.subviews.first as? NSButton {
                button.tag = draft.id
                button.font = font
                if column == "trim" {
                    button.title = "Trim pause \(draft.id + 1)"
                    button.state = draft.included ? .on : .off
                } else {
                    button.title = "Preview Pause \(draft.id + 1)"
                    button.isEnabled = previewEnabled
                }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let index = drafts.firstIndex(where: { $0.id == field.tag }) else { return }
            if field.identifier?.rawValue == "in" { drafts[index].inText = field.stringValue }
            else { drafts[index].outText = field.stringValue }
            changed?(drafts[index])
        }

        @objc private func toggle(_ button: NSButton) {
            guard let index = drafts.firstIndex(where: { $0.id == button.tag }) else { return }
            drafts[index].included = button.state == .on
            changed?(drafts[index])
        }

        @objc private func preview(_ button: NSButton) { audition?(button.tag) }
    }
}
