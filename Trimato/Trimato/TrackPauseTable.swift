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
        private weak var editingField: NSTextField?
        private weak var editingButton: NSButton?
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
                button.tag = draft.id
                button.font = font
                if column == "in" || column == "out" {
                    let label = "Pause \(draft.id + 1) \(column == "in" ? "In" : "Out")"
                    let value = column == "in" ? draft.inText : draft.outText
                    button.title = value
                    button.setAccessibilityLabel("\(label), \(value)")
                    button.setAccessibilityIdentifier("trimato.silence.pause.\(draft.id).\(column)")
                } else if column == "trim" {
                    button.title = "Trim pause \(draft.id + 1)"
                    button.state = draft.included ? .on : .off
                } else {
                    button.title = "Preview Pause \(draft.id + 1)"
                    button.isEnabled = previewEnabled
                }
            }
        }

        @objc private func editTime(_ button: NSButton) {
            // Finish any previous edit before opening another cell.
            finishEditing(accept: true, restoreFocus: false)
            guard let cell = button.superview as? NSTableCellView,
                  let window = button.window else { return }
            let field = NSTextField(string: button.title)
            field.isEditable = true
            field.isSelectable = true
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.font = font
            field.tag = button.tag
            field.identifier = button.identifier
            field.delegate = self
            field.setAccessibilityLabel("Pause \(button.tag + 1) \(button.identifier?.rawValue == "in" ? "In" : "Out")")
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            button.isHidden = true
            editingField = field
            editingButton = button
            window.makeFirstResponder(field)
            field.cell?.setAccessibilityFocused(true)
        }

        private func finishEditing(accept: Bool, restoreFocus: Bool) {
            guard let field = editingField, let button = editingButton else { return }
            let value = field.stringValue
            let window = field.window
            editingField = nil
            editingButton = nil
            // Clear tracking before ending editing to avoid a second commit from the delegate.
            if field.currentEditor() != nil { window?.makeFirstResponder(nil) }
            field.removeFromSuperview()
            button.isHidden = false
            if accept, let index = drafts.firstIndex(where: { $0.id == field.tag }) {
                let previous = field.identifier?.rawValue == "in" ? drafts[index].inText : drafts[index].outText
                if previous != value {
                    if field.identifier?.rawValue == "in" { drafts[index].inText = value }
                    else { drafts[index].outText = value }
                    if let cell = button.superview {
                        configure(cell, column: field.identifier?.rawValue ?? "", draft: drafts[index])
                    }
                    changed?(drafts[index])
                }
            }
            if restoreFocus {
                window?.makeFirstResponder(button)
                button.cell?.setAccessibilityFocused(true)
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, field === editingField else { return }
            finishEditing(accept: true, restoreFocus: false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard control === editingField else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                finishEditing(accept: true, restoreFocus: true)
            case #selector(NSResponder.cancelOperation(_:)):
                finishEditing(accept: false, restoreFocus: true)
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                let button = editingButton
                let window = control.window
                finishEditing(accept: true, restoreFocus: false)
                if let button {
                    if selector == #selector(NSResponder.insertBacktab(_:)) {
                        window?.selectKeyView(preceding: button)
                    } else {
                        window?.selectKeyView(following: button)
                    }
                    (window?.firstResponder as? NSView)?.setAccessibilityFocused(true)
                }
            default: return false
            }
            return true
        }

        @objc private func toggle(_ button: NSButton) {
            guard let index = drafts.firstIndex(where: { $0.id == button.tag }) else { return }
            drafts[index].included = button.state == .on
            changed?(drafts[index])
        }

        @objc private func preview(_ button: NSButton) { audition?(button.tag) }
    }
}
