import AppKit
import Combine
import SwiftUI
import Testing
@testable import Trimato

@MainActor
@Suite(.serialized)
struct TrackPauseTableTests {
    @MainActor final class Harness: ObservableObject {
        @Published var drafts: [TrackPauseDraft]
        @Published var previewEnabled = true
        var auditioned: Int?
        init() {
            var project = TrimatoProject()
            project.tracks = [TimelineTrack(name: "Audio", kind: .audio, clips: [TimelineClip(assetID: UUID(), name: "Take",
                segments: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 10)))])])]
            drafts = [1.0, 5.0].enumerated().map {
                TrackPauseDraft(id: $0.offset,
                    range: ProjectTimeRange(start: ProjectTime(seconds: $0.element), duration: ProjectTime(seconds: 1)),
                    project: project, frames: false, milliseconds: true)
            }
        }
    }
    struct Content: View {
        @ObservedObject var harness: Harness
        var body: some View {
            TrackPauseTable(drafts: harness.drafts, frames: false, previewEnabled: harness.previewEnabled,
                changed: { draft in
                    harness.drafts[draft.id] = draft
                    harness.previewEnabled = false
                }, audition: { harness.auditioned = $0 })
        }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @Test func nativeFieldsAreEditableAccessibleAndKeepTheirEditorAcrossUpdates() async throws {
        let harness = Harness()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: Content(harness: harness))
        window.contentView = root
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<100 {
            if descendants(root).contains(where: { $0 is NSTableView }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let table = try #require(descendants(root).compactMap { $0 as? NSTableView }.first)
        root.layoutSubtreeIfNeeded()
        #expect(table.accessibilityLabel() == "Detected Pauses")
        #expect(table.tableColumns[3].title.isEmpty)
        var labels: Set<String> = []
        for row in 0..<2 {
            for column in [1, 2] {
                let field = try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
                #expect(field.isEditable && field.isSelectable && field.isEnabled)
                // Resolve the field through the table's public accessibility hierarchy,
                // rather than inspecting the implementation's NSTextFieldCell directly.
                // AppKit's table accessibility proxies do not conform to the Swift
                // NSAccessibilityProtocol; read their public accessibility attributes.
                let accessibleRows = try #require(table.accessibilityAttributeValue(.rows) as? [NSObject])
                let accessibleRow = try #require(accessibleRows.dropFirst(row).first)
                let children = try #require(accessibleRow.accessibilityAttributeValue(.children) as? [NSObject])
                let accessibleColumn = try #require(children.dropFirst(column).first)
                let accessibleField: NSObject
                if accessibleColumn.accessibilityAttributeValue(.role) as? String == NSAccessibility.Role.textField.rawValue {
                    accessibleField = accessibleColumn
                } else {
                    let contents = try #require(accessibleColumn.accessibilityAttributeValue(.children) as? [NSObject])
                    accessibleField = try #require(contents.first {
                        $0.accessibilityAttributeValue(.role) as? String == NSAccessibility.Role.textField.rawValue
                    })
                }
                #expect(accessibleField.accessibilityAttributeValue(.role) as? String == NSAccessibility.Role.textField.rawValue)
                #expect(accessibleField.accessibilityIsAttributeSettable(.value))
                #expect(accessibleField.accessibilityAttributeValue(.roleDescription) as? String == NSAccessibility.Role.textField.description(with: nil))
                let label = try #require(field.accessibilityLabel())
                #expect(label == "Pause \(row + 1) \(column == 1 ? "In" : "Out")")
                #expect(labels.insert(label).inserted)
            }
        }
        let field = try #require(table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTextField)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
        editor.insertText("00:00:01.250", replacementRange: editor.selectedRange())
        for _ in 0..<100 {
            if harness.drafts[0].inText == "00:00:01.250" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.drafts[0].inText == "00:00:01.250")
        try await Task.sleep(for: .milliseconds(50))
        #expect(field.currentEditor() === editor)
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange().location == 12)
        #expect(!harness.previewEnabled)
        window.makeFirstResponder(table)
        #expect(field.stringValue == "00:00:01.250")
        let checkCell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)
        let checkbox = try #require(checkCell.subviews.first as? NSButton)
        #expect(checkbox.title == "Trim pause 2")
        checkbox.performClick(nil)
        #expect(!harness.drafts[1].included)
        harness.previewEnabled = true
        try await Task.sleep(for: .milliseconds(50))
        let previewCell = try #require(table.view(atColumn: 3, row: 1, makeIfNecessary: true) as? NSTableCellView)
        let button = try #require(previewCell.subviews.first as? NSButton)
        #expect(button.title == "Preview Pause 2")
        button.performClick(nil)
        #expect(harness.auditioned == 1)
    }
}
