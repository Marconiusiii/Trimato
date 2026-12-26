import SwiftUI

enum ExporterTab: String {
	case tracks = "Tracks"
	case video = "Video"
	case audio = "Audio"
	case companions = "Captions and Chapters"

	static func available(in session: ExporterSession) -> [Self] {
		let model = session.model
		let outputs = session.outputs
		var result: [Self] = []
		if session.individual { result.append(.tracks) }
		if session.kind == .movie || session.kind == .video || outputs.contains(where: { !$0.isAudio }) {
			result.append(.video)
		}
		if session.kind == .audio || outputs.contains(where: \.isAudio) ||
			(session.kind == .movie && (model.offersAudioChoice || (model.allowsAudioSettings && session.sound != nil))) {
			result.append(.audio)
		}
		if model.hasCaptions || (model.hasDescriptions && session.purpose != .web) || (model.hasChapters && session.kind != .audio) {
			result.append(.companions)
		}
		return result
	}
}

struct ExporterWindow: View {
	@ObservedObject var session: ExporterSession
	@ObservedObject var model: ExportFormatSelectionModel
	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
	@State private var selectedTab: ExporterTab?
	@State private var trackPage = 0
	@State private var conflictPage = 0
	@State private var audioExpanded = false
	@State private var videoExpanded = false
	@Environment(\.dismiss) private var dismiss
	@AppStorage(AppPreferenceKey.showMilliseconds) private var milliseconds = true

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(session.purpose.rawValue).editorFont(.headline).accessibilityAddTraits(.isHeader)
			if let task = session.task {
				ProgressView(session.status, value: session.progress)
					.accessibilityValue(ExportProgressSheet.accessibilityValue(session.progress))
				HStack {
					if session.purpose == .project || session.purpose == .web {
						Button("Save Export Report…", action: ExportReportSave.save)
					}
					Spacer()
					Button("Cancel Export") { task.cancel() }.keyboardShortcut(.cancelAction)
				}
			} else {
				settings
				Spacer(minLength: 0)
				HStack {
					Spacer()
					Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
					Button("Export") { session.start() }
						.keyboardShortcut(.defaultAction)
						.disabled(!session.destination.canExport || ExportNames.clean(session.name).isEmpty ||
							(session.individual && !session.tracks.contains { session.chosen.contains($0.id) }))
				}
			}
		}
		.padding(16)
		.frame(minWidth: 510 + 220 * (textSize.scale - 1), minHeight: 340)
		.onChange(of: session.kind) { _, _ in trackPage = 0 }
		.onChange(of: session.finished) { _, done in if done { dismiss() } }
		.onDisappear { session.close() }
		.sheet(isPresented: Binding(get: { !session.conflicts.isEmpty }, set: { if !$0 { session.cancelConfirmation() } })) {
			VStack(alignment: .leading, spacing: 16) {
				Text("Files already exist").editorFont(.headline).accessibilityAddTraits(.isHeader)
				let page = ExportPage(total: session.conflicts.count, page: conflictPage, textSize: textSize)
				ForEach(session.conflicts[page.rows], id: \.self) { name in
					Text(name).lineLimit(2).truncationMode(.middle)
				}
				ExportPageButtons(page: page, index: $conflictPage)
				HStack {
					Button("Cancel") { session.cancelConfirmation() }.keyboardShortcut(.cancelAction)
					Spacer()
					if session.canReplace { Button("Replace", role: .destructive) { session.start(.replace) } }
					Button("Keep Both") { session.start(.keep) }.keyboardShortcut(.defaultAction)
				}
			}
			.padding()
			.frame(width: 430 + 210 * (textSize.scale - 1))
			.editorAppearance()
			.onDisappear { conflictPage = 0 }
		}
		.sheet(isPresented: Binding(get: { session.issue != nil }, set: { if !$0 { session.issue = nil } })) {
			VStack(alignment: .leading, spacing: 16) {
				Text("Export").editorFont(.headline).accessibilityAddTraits(.isHeader)
				Text(session.issue ?? "").fixedSize(horizontal: false, vertical: true)
				HStack {
					if let report = session.failureReport {
						Button("Save Export Report…") { ExportReportSave.save(report) }
					}
					Spacer()
					Button("OK") { session.issue = nil }.keyboardShortcut(.defaultAction)
				}
			}.padding().frame(width: 440).editorAppearance()
		}
	}

	private var settings: some View {
		VStack(alignment: .leading, spacing: 9) {
			Form {
				TextField(session.purpose == .web ? "Folder name" : "File name", text: $session.name)
			}.formStyle(.columns)
			Button("Export Destination, \(session.destination.label)") {
				guard let window = NSApp.keyWindow else { return }
				Task {
					if let url = await ExportDestination.choose(in: window, initial: session.destination.folder) {
						do { session.destination = try session.destination.selecting(url) }
						catch { session.issue = error.localizedDescription }
					}
				}
			}
			.lineLimit(nil)
			if let marked = session.marked, session.purpose != .frame {
				Toggle("Export marked range only, \(time(marked.start)) to \(time(marked.end))", isOn: $session.useMarks)
			}
			options
		}
		.pickerStyle(.menu)
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	private func time(_ value: ProjectTime) -> String {
		ProjectTimecodeFormatter.string(value, milliseconds: milliseconds)
	}

	@ViewBuilder private var options: some View {
		switch session.purpose {
		case .waveform:
			WaveformImageOptionsControls(format: $session.waveformFormat, options: $session.waveformOptions)
		case .transcript, .captions:
			Picker("Format", selection: $session.textFormat) {
				ForEach(ExportTextFormat.allCases, id: \.self) { Text($0.title).tag($0) }
			}
		case .frame:
			LabeledContent("Frame", value: time(session.time))
			if model.hasCaptions { Toggle("Include captions", isOn: $model.includeCaptions) }
		case .web, .project, .clip:
			if session.purpose == .web {
				LabeledContent("Poster frame", value: time(session.time))
			} else {
				if session.kinds.count > 1 {
					Picker("Export type", selection: $session.kind) {
						ForEach(session.kinds, id: \.self) { kind in
							Text(session.purpose == .clip && kind == .movie ? "Video" : kind.rawValue).tag(kind)
						}
					}
				}
				if session.purpose == .project && (session.kind == .audio || session.kind == .video) {
					Picker("Output", selection: $session.delivery) {
						ForEach(TrackDelivery.allCases, id: \.self) { mode in
							Text(mode.label(video: session.kind == .video)).tag(mode)
						}
					}
				}
			}
			tabs
			estimate
		}
	}

	private var tabs: some View {
		let available = ExporterTab.available(in: session)
		let current = selectedTab.flatMap { available.contains($0) ? $0 : nil } ?? available.first ?? .video
		let control = TabView(selection: Binding(get: { current }, set: { selectedTab = $0 })) {
			if available.contains(.tracks) {
				tabContent { ProjectTrackExportView(session: session, index: $trackPage) }
					.tabItem { Text("Tracks") }.tag(ExporterTab.tracks)
			}
			if available.contains(.video) {
				tabContent { videoOptions }
					.tabItem { Text("Video") }.tag(ExporterTab.video)
			}
			if available.contains(.audio) {
				tabContent { audioOptions }
					.tabItem { Text("Audio") }.tag(ExporterTab.audio)
			}
			if available.contains(.companions) {
				tabContent { companions }
					.tabItem { Text("Captions and Chapters") }.tag(ExporterTab.companions)
			}
		}
		// Starting in macOS 15 the automatic style can move tabs to the scene toolbar.
		return Group {
			if #available(macOS 15, *) {
				control.tabViewStyle(.grouped)
			} else {
				control
			}
		}
		.frame(minHeight: 310 + 80 * (textSize.scale - 1))
		.onChange(of: available, initial: true) { _, _ in
			if selectedTab != current { selectedTab = current }
		}
	}

	private func tabContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
		VStack(alignment: .leading, spacing: 8, content: content)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
			.padding(10)
	}

	@ViewBuilder private var videoOptions: some View {
		if session.purpose != .web {
			Picker(session.kind == .separate ? "Video format" : "Format", selection: $model.selectedFormat) {
				ForEach(model.availableFormats, id: \.self) { Text($0.title).tag($0) }
			}
		}
		if model.selectedFormat != .original, let context = session.picture {
			VideoExportSettingsView(context: context, format: model.selectedFormat,
				audio: session.kind == .movie ? session.soundSettings : .automatic, settings: $model.video, expanded: $videoExpanded)
		}
	}

	@ViewBuilder private var audioOptions: some View {
		if session.kind == .audio {
			Picker("Format", selection: $model.selectedFormat) {
				ForEach(model.availableFormats, id: \.self) { Text($0.title).tag($0) }
			}
		}
		if session.kind == .movie && model.offersAudioChoice {
			Picker("Audio", selection: $model.audioMode) {
				ForEach(ExportAudioMode.allCases) { mode in
					Text(mode == .highQualityStereo && session.soundSettings.channels == .mono ? "Mix to mono" : mode.title)
						.tag(mode).disabled(mode == .preserveSpatial && model.spatialUnavailableReason != nil)
				}
			}
		}
		if session.kind == .separate {
			Picker("Audio format", selection: $session.audioFormat) {
				ForEach(model.allFormats.filter(\.isAudioOnly), id: \.self) { Text($0.title).tag($0) }
			}
		}
		if model.allowsAudioSettings, let sound = session.sound {
			AudioExportSettingsView(context: sound, format: session.soundFormat,
				settings: session.soundFormat.usesAAC ? $model.compressed : $model.lossless, expanded: $audioExpanded)
		}
	}

	@ViewBuilder private var companions: some View {
		if model.hasCaptions {
			Toggle("Include captions", isOn: $model.includeCaptions)
			if model.includeCaptions {
				if session.purpose == .web {
					Picker("Caption language", selection: $session.language) {
						ForEach(Locale.LanguageCode.isoLanguageCodes.map(\.identifier).sorted(), id: \.self) { code in
							Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
						}
					}
				} else {
					Picker("Captions", selection: $model.captionDelivery) {
						ForEach(CaptionDelivery.allCases.filter { $0 != .none && (session.canBurn || $0 != .burnedIn) }, id: \.self) {
							Text($0.title).tag($0)
						}
					}
				}
			}
		}
		if model.hasDescriptions && session.purpose != .web {
			Toggle("Export description transcript (WebVTT)", isOn: $model.exportDescriptions)
		}
		if model.hasChapters && session.kind != .audio {
			Toggle("Export YouTube Chapters", isOn: $model.exportChapters)
		}
	}

	@ViewBuilder private var estimate: some View {
		if session.individual {
			let sizes = session.outputs.compactMap { output -> Int64? in
				if output.isAudio {
					return session.sound.flatMap { AudioExportSizeEstimator.bytes($0, session.soundSettings, session.soundFormat) }
				}
				return session.picture.flatMap { VideoExportSizeEstimator.bytes($0, format: model.selectedFormat,
					video: model.selectedVideo, audio: .automatic, sound: nil, spatial: false) }
			}
			if !sizes.isEmpty && sizes.count == session.outputs.count {
				let size = ByteCountFormatter.string(fromByteCount: sizes.reduce(0, +), countStyle: .decimal)
				Text("Estimated total size, \(size)")
			}
		} else {
			ExportSizeView(context: session.picture, format: model.selectedFormat, video: model.selectedVideo,
				audio: session.soundSettings, sound: session.sound, spatial: session.kind == .movie && model.audioMode == .preserveSpatial)
				.id(session.useMarks)
		}
	}
}
