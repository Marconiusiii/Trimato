import AppKit
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum ExportFormat: String, CaseIterable, Equatable, Sendable {
    case original
    case h264MP4
    case compactMP4
    case hevcMP4
    case hevcMovie
    case h264QuickTime
    case proRes422LT
    case proRes422
    case proRes422HQ
    case m4a
    case m4aAppleLossless
    case flac
    case wav
    case wav24

    static let projectFormats: [ExportFormat] = [
        .h264MP4, .compactMP4, .hevcMP4, .h264QuickTime, .hevcMovie,
        .proRes422LT, .proRes422, .proRes422HQ,
        .m4a, .m4aAppleLossless, .flac, .wav, .wav24,
    ]

    var title: String {
        switch self {
        case .original: "Same as original"
        case .compactMP4: "MP4 for smaller files (H.264)"
        case .h264MP4: "MP4 for broad compatibility (H.264)"
        case .hevcMP4: "MP4 for smaller video files (HEVC)"
        case .hevcMovie: "QuickTime for smaller video files (HEVC)"
        case .h264QuickTime: "QuickTime for broad compatibility (H.264)"
        case .proRes422LT: "ProRes for editing, smaller files (422 LT)"
        case .proRes422: "ProRes for editing, standard quality (422)"
        case .proRes422HQ: "ProRes for editing, higher quality (422 HQ)"
        case .m4a: "Compressed audio (M4A AAC)"
        case .m4aAppleLossless: "Lossless audio (M4A Apple Lossless)"
        case .flac: "Lossless audio (FLAC)"
        case .wav: "Uncompressed audio (WAV, 16-bit)"
        case .wav24: "Uncompressed audio (WAV, 24-bit)"
        }
    }

    var fileExtension: String {
        switch self {
        case .original: ""
        case .h264MP4, .compactMP4, .hevcMP4: "mp4"
        case .hevcMovie, .h264QuickTime, .proRes422LT, .proRes422, .proRes422HQ: "mov"
        case .m4a, .m4aAppleLossless: "m4a"
        case .flac: "flac"
        case .wav, .wav24: "wav"
        }
    }

    var contentType: UTType {
        switch self {
        case .original: .data
        case .h264MP4, .compactMP4, .hevcMP4: .mpeg4Movie
        case .hevcMovie, .h264QuickTime, .proRes422LT, .proRes422, .proRes422HQ: .quickTimeMovie
        case .m4a, .m4aAppleLossless: UTType(filenameExtension: "m4a") ?? .audio
        case .flac: UTType(filenameExtension: "flac") ?? .audio
        case .wav, .wav24: UTType(filenameExtension: "wav") ?? .audio
        }
    }

    var fileType: AVFileType? {
        switch self {
        case .original: nil
        case .h264MP4, .compactMP4, .hevcMP4: .mp4
        case .hevcMovie, .h264QuickTime, .proRes422LT, .proRes422, .proRes422HQ: .mov
        case .m4a, .m4aAppleLossless: .m4a
        case .flac: AVFileType(rawValue: "org.xiph.flac")
        case .wav, .wav24: .wav
        }
    }

    var exportPreset: String? {
        switch self {
        case .original, .compactMP4, .proRes422LT, .proRes422HQ,
             .m4a, .m4aAppleLossless, .flac, .wav, .wav24: nil
        case .h264MP4, .h264QuickTime: AVAssetExportPresetHighestQuality
        case .hevcMP4, .hevcMovie: AVAssetExportPresetHEVCHighestQuality
        case .proRes422: AVAssetExportPresetAppleProRes422LPCM
        }
    }

    var isAudioOnly: Bool {
        switch self {
        case .m4a, .m4aAppleLossless, .flac, .wav, .wav24: true
        default: false
        }
    }

    // A shared budget for native and fallback compact exports; retain dimensions and cadence.
    static func compactVideoBitRate(width: Double, height: Double, frameRate: Double) -> Int {
        let pixels = max(width, 1) * max(height, 1)
        let rate = frameRate.isFinite && frameRate > 0 ? frameRate : 30
        return max(Int(pixels * rate * 0.08), 250_000)
    }

    var supportsHDR: Bool {
        [.original, .hevcMP4, .hevcMovie, .proRes422LT, .proRes422, .proRes422HQ].contains(self)
    }

    var supportsSpatialAudio: Bool {
        [.original, .hevcMovie, .h264QuickTime, .proRes422LT, .proRes422, .proRes422HQ].contains(self)
    }

    var requiresCustomVideoWriter: Bool {
        self == .compactMP4 || self == .proRes422LT || self == .proRes422 || self == .proRes422HQ
    }

    var supportsFastStart: Bool {
        switch self {
        case .h264MP4, .compactMP4, .hevcMP4, .h264QuickTime, .hevcMovie, .m4a, .m4aAppleLossless: true
        default: false
        }
    }

    func filename(for baseName: String, originalExtension: String? = nil) -> String {
        let outputExtension = self == .original ? (originalExtension ?? "") : fileExtension
        return outputExtension.isEmpty ? baseName : "\(baseName).\(outputExtension)"
    }
}

struct ExportSaveSelection {
    let format: ExportFormat
    let url: URL
    let captionDelivery: CaptionDelivery
    var exportDescriptions = false
    var exportChapters = false
    var audioMode: ExportAudioMode = .preserveSpatial
	var settings: AudioExportSettings = .automatic
}

nonisolated enum CaptionDelivery: String, CaseIterable, Identifiable, Sendable {
    case burnedIn
    case webVTT
    case subRip
    case none

    var id: Self { self }
    var title: String {
        switch self {
        case .burnedIn: "Burn Captions into Video"
        case .webVTT: "WebVTT Sidecar File"
        case .subRip: "SRT Sidecar File"
        case .none: "No Captions"
        }
    }
    var sidecarFormat: CaptionFileFormat? {
        switch self {
        case .webVTT: .webVTT
        case .subRip: .subRip
        default: nil
        }
    }
}

nonisolated enum ExportAudioMode: String, CaseIterable, Identifiable, Sendable {
    case preserveSpatial, highQualityStereo
    var id: Self { self }
    var title: String { self == .preserveSpatial ? "Preserve Spatial Audio" : "High-quality Stereo" }
    static let preferenceKey = "exportAudioMode"
    static var saved: Self { Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .preserveSpatial }
}

@MainActor
final class ExportFormatSelectionModel: ObservableObject {
    nonisolated static let pickerLabel = "Format"

	private var videoAudioMode: ExportAudioMode?
	@Published var audioOnly = false {
		didSet {
			guard audioOnly != oldValue else { return }
			if audioOnly {
				videoAudioMode = audioMode
				audioMode = .highQualityStereo
			} else if let saved = videoAudioMode {
				videoAudioMode = nil
				audioMode = saved
			}
            if let format = availableFormats.first, !availableFormats.contains(selectedFormat) { selectedFormat = format }
        }
    }
    @Published var includeCaptions = false
    @Published var selectedFormat: ExportFormat {
        didSet {
            if selectedFormat.isAudioOnly, captionDelivery == .burnedIn {
                captionDelivery = .webVTT
            }
            formatChanged?(selectedFormat)
        }
    }
    @Published var audioMode: ExportAudioMode = .highQualityStereo {
        didSet {
            if !availableFormats.contains(selectedFormat), let first = availableFormats.first { selectedFormat = first }
        }
    }
	var audioContext: AudioExportContext?
	@Published var compressed = AudioExportSettings.automatic
	@Published var lossless = AudioExportSettings.automatic
	var allowsAudioSettings: Bool {
		selectedFormat != .original && !(offersAudioChoice && !audioOnly && audioMode == .preserveSpatial)
	}
	var selectedSettings: AudioExportSettings {
		guard allowsAudioSettings, let audioContext else { return .automatic }
		return audioContext.selection(selectedFormat.usesAAC ? compressed : lossless, format: selectedFormat)
	}
	var allFormats: [ExportFormat] = []
    var offersAudioChoice = false
    var spatialUnavailableReason: String?
    var availableFormats: [ExportFormat] {
        let formats = allFormats.filter { $0.isAudioOnly == audioOnly }
        guard offersAudioChoice, !audioOnly else { return formats }
        return formats.filter { audioMode == .preserveSpatial ? $0.supportsSpatialAudio : $0 != .original }
    }
    var audioSummary: String {
        if audioMode == .preserveSpatial { return "Keeps spatial sound and a stereo playback alternative. Audio changes use uncompressed audio and produce larger files." }
        switch selectedFormat {
        case .proRes422LT, .proRes422, .proRes422HQ, .wav24: return "Stereo with uncompressed 24-bit audio."
        case .wav: return "Stereo with uncompressed 16-bit audio. Choose 24-bit WAV for greater precision."
        case .m4aAppleLossless, .flac: return "Stereo with lossless audio encoding."
        default: return "Stereo with high-quality AAC audio. AAC uses lossy compression."
        }
    }
    @Published var captionDelivery: CaptionDelivery
    let hasCaptions: Bool
    let hasDescriptions: Bool
    let outputSummary: String?
    @Published var exportDescriptions = true
    let hasChapters: Bool
    @Published var exportChapters = true

    fileprivate var formatChanged: ((ExportFormat) -> Void)?

    init(selectedFormat: ExportFormat, hasCaptions: Bool, hasDescriptions: Bool = false, outputSummary: String? = nil,
         hasChapters: Bool = false) {
        self.selectedFormat = selectedFormat
        self.audioOnly = selectedFormat.isAudioOnly
        self.captionDelivery = selectedFormat.isAudioOnly ? .webVTT : .burnedIn
        self.hasCaptions = hasCaptions
        self.outputSummary = outputSummary
        self.hasDescriptions = hasDescriptions
        self.hasChapters = hasChapters
    }
}

private struct ExportFormatAccessoryView: View {
    static let fieldWidth: CGFloat = 420
    @ObservedObject var model: ExportFormatSelectionModel
    let formats: [ExportFormat]

    var body: some View {
        VStack {
            if formats.contains(where: \.isAudioOnly), formats.contains(where: { !$0.isAudioOnly }) {
                Picker("Export type", selection: $model.audioOnly) {
                    Text("Video").tag(false)
                    Text("Audio only").tag(true)
                }.frame(width: Self.fieldWidth)
            }
            Picker(ExportFormatSelectionModel.pickerLabel, selection: $model.selectedFormat) {
                ForEach(model.availableFormats, id: \.self) { format in
                    Text(format.title).tag(format)
                }
            }
            .frame(width: Self.fieldWidth)
            if model.hasChapters, !model.audioOnly {
                Toggle("Export YouTube Chapters", isOn: $model.exportChapters)
            }
            if model.offersAudioChoice && !model.audioOnly {
                Picker("Audio", selection: $model.audioMode) {
                    ForEach(ExportAudioMode.allCases) { mode in
						Text(mode == .highQualityStereo && (model.selectedFormat.usesAAC ? model.compressed : model.lossless).channels == .mono ? "Mix to mono" : mode.title).tag(mode)
                            .disabled(mode == .preserveSpatial && model.spatialUnavailableReason != nil)
                    }
                }.frame(width: Self.fieldWidth)
				if model.selectedSettings == .automatic {
					Text(model.audioSummary).frame(width: Self.fieldWidth, alignment: .leading).fixedSize(horizontal: false, vertical: true)
				}
                if let reason = model.spatialUnavailableReason {
                    Text(reason).frame(width: Self.fieldWidth, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
			if model.allowsAudioSettings, let context = model.audioContext {
				AudioExportSettingsView(context: context, format: model.selectedFormat,
					settings: model.selectedFormat.usesAAC ? $model.compressed : $model.lossless)
					.frame(width: Self.fieldWidth)
			}
			if !model.selectedFormat.isAudioOnly, let summary = model.outputSummary {
                Text(model.selectedFormat == .compactMP4 ? "SDR video" : summary)
                    .frame(width: Self.fieldWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.hasCaptions {
                Toggle("Include captions", isOn: $model.includeCaptions)
                Picker("Captions", selection: $model.captionDelivery) {
                    ForEach(CaptionDelivery.allCases.filter { $0 != .none }) { delivery in
                        Text(delivery.title).tag(delivery)
                            .disabled(delivery == .burnedIn && model.selectedFormat.isAudioOnly)
                    }
                }
                .disabled(!model.includeCaptions)
                .frame(width: Self.fieldWidth)
            }
            if model.hasDescriptions {
                Toggle("Export description transcript (WebVTT)", isOn: $model.exportDescriptions)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 15)
    }
}

@MainActor
final class ExportSavePanel {
    let panel = NSSavePanel()
    let formatModel: ExportFormatSelectionModel

    private let formats: [ExportFormat]
    private let originalExtension: String?
    private let originalContentType: UTType?

    init(
        title: String,
        baseName: String,
        formats: [ExportFormat],
        hasCaptions: Bool = false,
        hasDescriptions: Bool = false,
        hasChapters: Bool = false,
        outputSummary: String? = nil,
        offersAudioChoice: Bool = false,
        spatialUnavailableReason: String? = nil,
        originalExtension: String? = nil,
		originalContentType: UTType? = nil,
		audioContext: AudioExportContext? = nil
    ) {
        precondition(!formats.isEmpty)
        self.formats = formats
        self.originalExtension = originalExtension
        self.originalContentType = originalContentType
        self.formatModel = ExportFormatSelectionModel(selectedFormat: formats[0], hasCaptions: hasCaptions, hasDescriptions: hasDescriptions, outputSummary: outputSummary, hasChapters: hasChapters)

		formatModel.audioContext = audioContext
		formatModel.allFormats = formats
        formatModel.offersAudioChoice = offersAudioChoice
        formatModel.spatialUnavailableReason = spatialUnavailableReason ?? (offersAudioChoice && !formats.contains(where: \.supportsSpatialAudio)
            ? "Spatial Audio export requires a QuickTime video format." : nil)
		if offersAudioChoice && !formatModel.audioOnly {
			formatModel.audioMode = formatModel.spatialUnavailableReason == nil ? .saved : .highQualityStereo
        }

        panel.title = title
        panel.prompt = "Export"
        panel.nameFieldLabel = "Export As:"
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false

        let accessory = NSHostingView(rootView: ExportFormatAccessoryView(
            model: formatModel,
            formats: formats
        ).editorAppearance()
            .fixedSize(horizontal: false, vertical: true))
		accessory.sizingOptions = [.intrinsicContentSize, .minSize, .preferredContentSize]
		let size = accessory.fittingSize
        accessory.setFrameSize(NSSize(width: size.width, height: size.height.rounded(.up)))
        panel.accessoryView = accessory

        panel.nameFieldStringValue = formatModel.selectedFormat.filename(
            for: baseName,
            originalExtension: originalExtension
        )
        apply(format: formatModel.selectedFormat, replacingFilenameExtension: false)
        formatModel.formatChanged = { [weak self] format in
            self?.apply(format: format, replacingFilenameExtension: true)
        }
    }

    func selection(parentWindow: NSWindow) async -> ExportSaveSelection? {
        let response = await panel.beginSheetModal(for: parentWindow)
        guard response == .OK, let url = panel.url else { return nil }
		if formatModel.offersAudioChoice && !formatModel.audioOnly { UserDefaults.standard.set(formatModel.audioMode.rawValue, forKey: ExportAudioMode.preferenceKey) }
        return ExportSaveSelection(
            format: selectedFormat,
            url: url,
            captionDelivery: formatModel.hasCaptions && formatModel.includeCaptions ? formatModel.captionDelivery : .none,
            exportDescriptions: formatModel.hasDescriptions && formatModel.exportDescriptions,
            exportChapters: formatModel.hasChapters && !formatModel.audioOnly && formatModel.exportChapters,
			audioMode: formatModel.audioMode,
			settings: formatModel.selectedSettings
        )
    }

    var selectedFormat: ExportFormat {
        formatModel.selectedFormat
    }

    func applySelectedFormat() {
        apply(format: selectedFormat, replacingFilenameExtension: true)
    }

    private func apply(format: ExportFormat, replacingFilenameExtension: Bool) {
        panel.allowedContentTypes = [contentType(for: format)]
        guard replacingFilenameExtension else { return }
        let currentName = panel.nameFieldStringValue
        let baseName = URL(fileURLWithPath: currentName)
            .deletingPathExtension()
            .lastPathComponent
        panel.nameFieldStringValue = format.filename(
            for: baseName,
            originalExtension: originalExtension
        )
    }

    private func contentType(for format: ExportFormat) -> UTType {
        if format == .original { return originalContentType ?? .data }
        return format.contentType
    }
}

@MainActor
final class CaptionExportSavePanel {
    enum Format: CaseIterable {
        case webVTT
        case subRip
        case plainText

        var title: String {
            switch self {
            case .webVTT: "WebVTT"
            case .subRip: "SRT"
            case .plainText: "Plain Text"
            }
        }

        var fileExtension: String {
            switch self {
            case .webVTT: "vtt"
            case .subRip: "srt"
            case .plainText: "txt"
            }
        }

        var contentType: UTType {
            switch self {
            case .webVTT: .webVTTCaption
            case .subRip: .subRipCaption
            case .plainText: .plainText
            }
        }

        var captionFileFormat: CaptionFileFormat? {
            switch self {
            case .webVTT: .webVTT
            case .subRip: .subRip
            case .plainText: nil
            }
        }
    }

    private let panel = NSSavePanel()
    private let formatPicker = NSPopUpButton()

    init(baseName: String, title: String = "Export Captions") {
        panel.title = title
        panel.prompt = "Export"
        panel.nameFieldLabel = "Export As:"
        panel.nameFieldStringValue = "\(baseName).vtt"
        panel.allowedContentTypes = [.webVTTCaption]
        panel.isExtensionHidden = false
        formatPicker.addItems(withTitles: Format.allCases.map(\.title))
        formatPicker.target = self
        formatPicker.action = #selector(formatChanged)
        let formatLabel = NSTextField(labelWithString: "Format")
        formatLabel.setAccessibilityElement(false)
        formatPicker.setAccessibilityTitleUIElement(formatLabel)
        let accessory = NSStackView(views: [formatLabel, formatPicker])
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        panel.accessoryView = accessory
    }

    var selectedFormat: Format {
        Format.allCases[formatPicker.indexOfSelectedItem]
    }

    func selection(parentWindow: NSWindow) async -> (URL, Format)? {
        let response = await panel.beginSheetModal(for: parentWindow)
        guard response == .OK, let url = panel.url else { return nil }
        return (url, selectedFormat)
    }

    @objc private func formatChanged() {
        let format = selectedFormat
        panel.allowedContentTypes = [format.contentType]
        let base = URL(fileURLWithPath: panel.nameFieldStringValue).deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(base).\(format.fileExtension)"
    }
}
