import SwiftUI

struct CaptionFinalizationResultsView: View {
    @AppStorage(AppPreferenceKey.showMilliseconds) private var showMilliseconds = true
    let report: CaptionFinalizationReport
    @ObservedObject var focusRequest: NativeModalFocusRequest
    let showCaption: (UUID) -> Void
    let done: () -> Void

    @State private var selection: UUID?
    @FocusState private var resultsFocused: Bool
    @FocusState private var doneKeyboardFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Finalize Captions")
                .font(.title2)
                .accessibilityAddTraits(.isHeader)

            Text(summary)

            if let fatalError = report.fatalError {
                Text(fatalError)
                    .textSelection(.enabled)
            } else {
                Table(report.issues, selection: $selection) {
                    TableColumn("Caption") { issue in
                        Text(issue.displayName)
                            .lineLimit(2)
                    }
                    .width(min: 180, ideal: 240)

                    TableColumn("Marked Time") { issue in
                        Text(markedTime(for: issue))
                    }
                    .width(min: 150, ideal: 180)

                    TableColumn("Problem") { issue in
                        Text(problem(for: issue))
                            .lineLimit(3)
                    }
                    .width(min: 250, ideal: 330)
                }
                .frame(width: 720, height: 300)
                .focused($resultsFocused)
            }

            HStack {
                Spacer()
                if report.fatalError == nil {
                    NativeDefaultButton(
                        title: "Show Caption",
                        isEnabled: selection != nil,
                        action: showSelectedCaption
                    )
                }
                Button("Done", action: done)
                    .keyboardShortcut(.cancelAction)
                    .focused($doneKeyboardFocused)
            }
        }
        .padding(24)
        .frame(minWidth: 520)
        .onChange(of: focusRequest.revision) { _, revision in
            guard revision > 0 else { return }
            Task { @MainActor in
                await Task.yield()
                selection = report.issues.first?.id
                if report.fatalError == nil, !report.issues.isEmpty {
                    resultsFocused = true
                } else {
                    doneKeyboardFocused = true
                }
            }
        }
    }

    private var summary: String {
        if report.fatalError != nil {
            return "Captions could not be finalized."
        }
        let finalized = report.finalizedPassages == 1
            ? "1 passage was finalized."
            : "\(report.finalizedPassages) passages were finalized."
        let remaining = report.issues.count == 1
            ? "1 passage still needs editing."
            : "\(report.issues.count) passages still need editing."
        return "\(finalized) \(remaining)"
    }

    private func markedTime(for issue: CaptionFinalizationIssue) -> String {
        "\(ProjectInfoTimeFormatter.string(issue.markedStart, milliseconds: showMilliseconds)) to \(ProjectInfoTimeFormatter.string(issue.markedEnd, milliseconds: showMilliseconds))"
    }

    private func problem(for issue: CaptionFinalizationIssue) -> String {
        guard let required = issue.requiredDuration else { return issue.message }
        let requiredTime = ProjectInfoTimeFormatter.string(ProjectTime(seconds: required), milliseconds: showMilliseconds)
        let availableTime = ProjectInfoTimeFormatter.string(ProjectTime(seconds: issue.availableDuration), milliseconds: showMilliseconds)
        return "\(issue.message) Required time: \(requiredTime). Available time: \(availableTime)."
    }

    private func showSelectedCaption() {
        guard let selection else { return }
        showCaption(selection)
    }
}

struct CaptionImportResultsView: View {
	let report: CaptionImportReport
	@Environment(\.dismiss) private var dismiss
	@State private var selection: UUID?

	var body: some View {
		VStack(alignment: .leading, spacing: EditorTheme.sectionSpacing) {
			Text("Caption Import Results").editorFont(.title2).accessibilityAddTraits(.isHeader)
			Text(report.summary).editorFont(.body)
			if !report.rows.isEmpty {
				Table(report.rows, selection: $selection) {
					TableColumn("File", value: \.file)
					TableColumn("Caption") { row in
						Text(row.issue.number == 0 ? "" : String(row.issue.number))
					}
					TableColumn("Start", value: \.issue.time)
					TableColumn("Result", value: \.issue.message).width(min: 220)
				}
				.frame(minWidth: 640, minHeight: 180, idealHeight: 240)
				if let row = report.rows.first(where: { $0.id == selection }) {
					Text(row.issue.message).editorFont(.body)
					if !row.issue.text.isEmpty {
						Text(row.issue.text).editorFont(.body).textSelection(.enabled)
					}
				}
			}
			HStack {
				Spacer()
				Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
			}
		}
		.padding(EditorTheme.dialogPadding)
		.frame(minWidth: 360)
	}
}
