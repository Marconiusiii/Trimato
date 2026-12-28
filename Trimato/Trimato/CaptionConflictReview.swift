import SwiftUI

struct CaptionConflictReview: View {
	struct ID: Identifiable { let id: UUID }
	@ObservedObject var controller: ProjectController
	let sourceID: UUID

	var body: some View {
		VStack(alignment: .leading, spacing: EditorTheme.sectionSpacing) {
			if let source = controller.project.captionSource(sourceID), let id = source.conflicts.first {
				Text("Review Caption Changes").editorFont(.title2).accessibilityAddTraits(.isHeader)
				Text(source.name).editorFont(.body)
				let local = controller.project.captionCue(id: id)
				let file = source.baseline.first { $0.id == id }
				version("Project", local)
				version("File", file)
				HStack {
					Button("Review Later") { controller.captionConflict = nil }.keyboardShortcut(.cancelAction)
					Spacer()
					Button(local == nil ? "Keep Deleted" : "Keep Project Caption") {
						controller.resolveCaption(sourceID, cueID: id, useFile: false)
					}
					Button(file == nil ? "Delete Caption" : "Use File Caption") {
						controller.resolveCaption(sourceID, cueID: id, useFile: true)
					}
				}
			}
		}
		.frame(minWidth: 480, idealWidth: 560)
		.padding(EditorTheme.dialogPadding)
	}

	private func version(_ name: String, _ cue: CaptionCue?) -> some View {
		let time = RecordingTimeFormat(milliseconds: true)
		let detail = cue.map { "\(time.format($0.start.seconds)) to \(time.format($0.end.seconds)). \($0.text)" } ?? "Deleted"
		return Text("\(name). \(detail)").editorFont(.body).textSelection(.enabled)
	}
}
