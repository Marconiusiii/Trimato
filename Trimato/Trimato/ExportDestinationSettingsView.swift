import SwiftUI

struct ExportDestinationSettingsView: View {
	@AppStorage(AppPreferenceKey.exportDestination) private var mode = ExportDestinationMode.choose
	@State private var destination = ExportDestination()
	@State private var error: String?

	var body: some View {
		Text("Export Destination").editorFont(.headline).accessibilityAddTraits(.isHeader)
		GroupBox {
			VStack(alignment: .leading, spacing: 12) {
				Picker("Default Export Destination", selection: $mode) {
					ForEach(ExportDestinationMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
				}
				.pickerStyle(.menu)
				if mode == .custom {
					Button("Export Destination, \(destination.label)") {
						guard let window = NSApp.keyWindow else { return }
						Task {
							guard let url = await ExportDestination.choose(in: window, initial: destination.folder) else { return }
							do {
								try ExportDestination.remember(url, key: AppPreferenceKey.exportCustom)
								destination = ExportDestination()
								error = nil
							} catch { self.error = "Trimato couldn’t remember this folder. Choose another folder." }
						}
					}
					if let error { Text(error) }
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.onChange(of: mode, initial: true) { _, _ in
			destination = ExportDestination()
			error = nil
		}
	}
}
