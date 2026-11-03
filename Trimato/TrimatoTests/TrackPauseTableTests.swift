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
        var editRequest: TrackPauseTimeRequest?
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
                }, audition: { harness.auditioned = $0 }, editTime: { harness.editRequest = $0 })
        }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @Test func timeButtonsRequestModalEditingWithoutChangingCells() async throws {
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
                #expect(button.title.hasPrefix("Pause \(row + 1), "))
                #expect(button.accessibilityLabel() == button.title)
                #expect(button.accessibilityHelp() == nil)
                #expect(button.toolTip == nil)
                #expect(labels.insert("\(column):\(button.title)").inserted)
                #expect(cell.subviews.count == 1)
            }
        }
        let cell = try #require(table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTableCellView)
        let timeButton = try #require(cell.subviews.first as? NSButton)
        timeButton.performClick(nil)
        let request = try #require(harness.editRequest)
        #expect(request.draftID == 0)
        #expect(request.isIn)
        #expect(request.value == "00:00:01.000")
        #expect(request.title == "Pause 1 In")
        #expect(cell.subviews.count == 1)
        #expect(!timeButton.isHidden)
        #expect(harness.drafts[0].inText == "00:00:01.000")
        request.restoreFocus()
        #expect(window.firstResponder === timeButton)
        let outCell = try #require(table.view(atColumn: 2, row: 1, makeIfNecessary: true) as? NSTableCellView)
        let outButton = try #require(outCell.subviews.first as? NSButton)
        outButton.performClick(nil)
        #expect(harness.editRequest?.title == "Pause 2 Out")
        #expect(harness.editRequest?.value == "00:00:06.000")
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
