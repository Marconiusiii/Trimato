import SwiftUI

struct ExportPage {
	let index: Int
	let count: Int
	let rows: Range<Int>

	init(total: Int, page: Int, textSize: InterfaceTextSize) {
		let capacity = max(3, Int(6 / textSize.scale))
		count = max(1, (total + capacity - 1) / capacity)
		index = min(max(0, page), count - 1)
		let start = index * capacity
		rows = start..<min(total, start + capacity)
	}
}

struct ExportPageButtons: View {
	let page: ExportPage
	@Binding var index: Int

	var body: some View {
		if page.count > 1 {
			HStack {
				Button("Previous Page") { index = page.index - 1 }
					.disabled(page.index == 0)
				Text("Page \(page.index + 1) of \(page.count)")
				Button("Next Page") { index = page.index + 1 }
					.disabled(page.index + 1 == page.count)
			}
		}
	}
}

struct ProjectTrackExportView: View {
	@ObservedObject var session: ExporterSession
	@Binding var index: Int
	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard

	var body: some View {
		let tracks = session.tracks
		let page = ExportPage(total: tracks.count, page: index, textSize: textSize)
		ForEach(tracks[page.rows], id: \.id) { track in
			let duplicate = tracks.filter { $0.name == track.name }
			let label = duplicate.count > 1 ? "\(track.name) \((duplicate.firstIndex(where: { $0.id == track.id }) ?? 0) + 1)" : track.name
			Toggle(label, isOn: Binding(get: { session.chosen.contains(track.id) }, set: { selected in
				if selected { session.chosen.insert(track.id) }
				else { session.chosen.remove(track.id) }
			}))
			.lineLimit(1)
			.truncationMode(.middle)
		}
		ExportPageButtons(page: page, index: $index)
		HStack {
			Button("Select All") { selectAll(true) }
			Button("Deselect All") { selectAll(false) }
		}
	}

	private func selectAll(_ selected: Bool) {
		let ids = session.tracks.map(\.id)
		if selected { session.chosen.formUnion(ids) }
		else { session.chosen.subtract(ids) }
		guard !AudioCaptureSession.suppressesAnnouncements, let window = NSApp.keyWindow else { return }
		NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
			.announcement: selected ? "All Tracks Selected" : "All Tracks Deselected",
			.priority: NSAccessibilityPriorityLevel.high.rawValue
		])
	}
}
