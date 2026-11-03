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

    @Test func timeButtonsOpenEditorsAndAcceptCancelAndTab() async throws {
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
                let cell = try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)
                let button = try #require(cell.subviews.first as? NSButton)
                let label = try #require(button.accessibilityLabel())
                #expect(label.hasPrefix("Pause \(row + 1) \(column == 1 ? "In" : "Out"), "))
                #expect(labels.insert(label).inserted)
                #expect(cell.subviews.count == 1)
            }
        }
        let cell = try #require(table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTableCellView)
        let timeButton = try #require(cell.subviews.first as? NSButton)
        // Activate the actual button; the test does not force focus into an editor.
        timeButton.performClick(nil)
        let field = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first)
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(timeButton.isHidden)
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange().length == (field.stringValue as NSString).length)
        editor.insertText("00:00:01.250", replacementRange: editor.selectedRange())
        #expect(harness.drafts[0].inText == "00:00:01.000")
        // Unrelated table updates must not replace the active editor.
        harness.previewEnabled = false
        try await Task.sleep(for: .milliseconds(50))
        #expect(field.currentEditor() === editor)
        #expect(editor.selectedRange().location == 12)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(harness.drafts[0].inText == "00:00:01.250")
        #expect(timeButton.title == "00:00:01.250")
        #expect(!timeButton.isHidden)
        #expect(field.superview == nil)
        #expect(window.firstResponder === timeButton)

        harness.previewEnabled = true
        timeButton.performClick(nil)
        let cancelField = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first)
        let cancelEditor = try #require(cancelField.currentEditor() as? NSTextView)
        cancelEditor.insertText("00:00:01.750", replacementRange: cancelEditor.selectedRange())
        cancelEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(harness.drafts[0].inText == "00:00:01.250")
        #expect(timeButton.title == "00:00:01.250")
        #expect(harness.previewEnabled)
        #expect(window.firstResponder === timeButton)

        timeButton.performClick(nil)
        let tabField = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first)
        let tabEditor = try #require(tabField.currentEditor() as? NSTextView)
        tabEditor.insertText("00:00:01.500", replacementRange: tabEditor.selectedRange())
        tabEditor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(harness.drafts[0].inText == "00:00:01.500")
        #expect(!harness.previewEnabled)
        #expect(tabField.superview == nil)
        #expect(window.firstResponder !== tabEditor)
        #expect(window.firstResponder !== timeButton)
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
