import SwiftUI

struct ProjectTrackExportView: View {
	@ObservedObject var session: ExporterSession

	var body: some View {
		if session.kind == .audio || session.kind == .video {
			Picker("Output", selection: $session.delivery) {
				ForEach(TrackDelivery.allCases, id: \.self) { mode in
					Text(mode.label(video: session.kind == .video)).tag(mode)
				}
			}
		}
		if session.individual {
			Text("Tracks").editorFont(.headline).accessibilityAddTraits(.isHeader)
			ForEach(session.tracks, id: \.id) { track in
				let duplicate = session.tracks.filter { $0.name == track.name }
				let label = duplicate.count > 1 ? "\(track.name) \((duplicate.firstIndex(where: { $0.id == track.id }) ?? 0) + 1)" : track.name
				Toggle(label, isOn: Binding(get: { session.chosen.contains(track.id) }, set: { selected in
					if selected { session.chosen.insert(track.id) }
					else { session.chosen.remove(track.id) }
				}))
			}
			HStack {
				Button("Select All") { session.chosen.formUnion(session.tracks.map(\.id)) }
				Button("Deselect All") { session.chosen.subtract(session.tracks.map(\.id)) }
			}
		}
	}
}
