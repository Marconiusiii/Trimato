import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum WaveformImageFormat: String, CaseIterable {
    case svg, png

    var title: String {
        switch self {
        case .svg: "SVG (Scalable Image)"
        case .png: "PNG (Grayscale Image)"
        }
    }

    var contentType: UTType { self == .svg ? .svg : .png }
}

nonisolated struct WaveformImageOptions: Equatable, Sendable {
	enum Height: String, CaseIterable {
		case fitToPage = "Fit to Page"
		case audioLevels = "Use Audio Levels"
	}

	enum Detail: Int, CaseIterable {
		case moreDetail = 60
		case widerSpacing = 50

		var title: String { "\(rawValue) sample positions" }
		var strokeWidth: Int { self == .moreDetail ? 4 : 5 }
	}

	var height = Height.fitToPage
	var detail = Detail.moreDetail
}

@MainActor
final class WaveformImageSavePanel {
    private let panel = NSSavePanel()
    private var format = WaveformImageFormat.svg
	private var options = WaveformImageOptions()

    init(baseName: String) {
        panel.title = "Export Waveform Image"
        panel.prompt = "Export"
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = "\(baseName).\(format.rawValue)"
		let accessory = NSHostingView(rootView: WaveformImageOptionsControls(
			formatChanged: { [weak self] in self?.selectFormat($0) },
			optionsChanged: { [weak self] in self?.options = $0 }
		).editorAppearance())
		accessory.frame = NSRect(x: 0, y: 0, width: 350, height: max(104, accessory.fittingSize.height))
        panel.accessoryView = accessory
    }

    private func selectFormat(_ format: WaveformImageFormat) {
        self.format = format
        panel.allowedContentTypes = [format.contentType]
        let name = panel.nameFieldStringValue as NSString
        panel.nameFieldStringValue = "\(name.deletingPathExtension).\(format.rawValue)"
    }

	func selection(parentWindow: NSWindow) async -> (url: URL, format: WaveformImageFormat, options: WaveformImageOptions)? {
		guard await panel.beginSheetModal(for: parentWindow) == .OK, let url = panel.url else { return nil }
		return (url, format, options)
	}
}

struct WaveformImageOptionsControls: View {
	var formatChanged: (WaveformImageFormat) -> Void
	var optionsChanged: (WaveformImageOptions) -> Void
	@State private var format = WaveformImageFormat.svg
	@State private var options = WaveformImageOptions()

	var body: some View {
		Form {
			Picker("Format", selection: $format) {
				ForEach(WaveformImageFormat.allCases, id: \.self) { Text($0.title).tag($0) }
			}
			Picker("Waveform Height", selection: $options.height) {
				ForEach(WaveformImageOptions.Height.allCases, id: \.self) { Text($0.rawValue).tag($0) }
			}
			Picker("Sample Detail", selection: $options.detail) {
				ForEach(WaveformImageOptions.Detail.allCases, id: \.self) { Text($0.title).tag($0) }
			}
		}
		.formStyle(.columns)
		.pickerStyle(.menu)
		.padding(.horizontal)
		.onChange(of: format) { _, format in formatChanged(format) }
		.onChange(of: options) { _, options in optionsChanged(options) }
	}
}

nonisolated enum WaveformImageExporter {
    private static let widthInches = 11
    private static let heightInches = 8.5
	private static let unitsPerInch: CGFloat = 100
	private static let width = CGFloat(widthInches) * unitsPerInch
	private static let height = heightInches * unitsPerInch
    private static let dpi = 300
	private static let pageMargin = 0.5 * unitsPerInch
	private static let brailleBandHeight = 1.5 * unitsPerInch
	private static let centerlineWidth: CGFloat = 5
    private static let waveformGray: CGFloat = 128.0 / 255
    private static let brailleBandTop = height - pageMargin - brailleBandHeight
    // Keep the outer edge of each rounded stroke inside the artwork area.
	private static let plotInset = pageMargin + centerlineWidth / 2
    private static let centerY = (pageMargin + brailleBandTop) / 2

    enum ExportError: LocalizedError {
        case noAudio, cannotEncode

        var errorDescription: String? {
            switch self {
            case .noAudio: "Choose a passage that contains audio."
            case .cannotEncode: "The waveform image could not be created."
            }
        }
    }

    static func sourceRanges(in timeline: ClipEditTimeline, inMarker: CMTime?, outMarker: CMTime?) -> [CMTimeRange] {
        if inMarker == nil, outMarker == nil { return timeline.sourceRanges }
        guard let inMarker, let outMarker, inMarker.isNumeric, outMarker.isNumeric,
              inMarker >= .zero, inMarker < outMarker, outMarker <= timeline.duration else { return [] }
        return timeline.sourceRanges(in: CMTimeRange(start: inMarker, end: outMarker))
    }

	@concurrent
	static func export(
		asset: AVAsset, sourceRanges: [CMTimeRange], protecting sourceURL: URL,
		format: WaveformImageFormat, to destination: URL, mix: StandaloneClipMix? = nil,
		options: WaveformImageOptions = .init(), progress: @escaping @MainActor @Sendable (Double) -> Void
	) async throws {
        try ExportFileCommit.protectSources([sourceURL], destination: destination)
		let waveform = try await analyze(asset: asset, sourceRanges: sourceRanges, mix: mix, options: options) {
            progress($0 * 0.95)
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        let stagingDirectory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: stagingDirectory) }
        let staged = stagingDirectory.appendingPathComponent("waveform", conformingTo: format.contentType)
        switch format {
        case .svg:
			try svg(waveform.samples, detail: options.detail).write(to: staged, atomically: false, encoding: .utf8)
        case .png:
			try writePNG(waveform.samples, detail: options.detail, to: staged)
        }
        try ExportFileCommit.protectSources([sourceURL], destination: destination)
        try ExportFileCommit.commit(staged, to: destination)
    }

	static func analyze(
		asset: AVAsset, sourceRanges: [CMTimeRange], mix: StandaloneClipMix? = nil,
		options: WaveformImageOptions = .init(), progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
	) async throws -> AudioWaveformData {
        guard !sourceRanges.isEmpty else { throw ExportError.noAudio }
        let selectedAudio = try await EditedCompositionBuilder.audioAsset(asset: asset, sourceRanges: sourceRanges)
		let audioMix = try await mix?.audioMix(for: selectedAudio)
		let waveform = try await AudioWaveformAnalyzer.analyzeForExport(
			asset: selectedAudio, audioMix: audioMix, maximumCount: options.detail.rawValue,
			normalize: options.height == .fitToPage, progress: progress
		)
        guard !waveform.samples.isEmpty else { throw ExportError.noAudio }
        return waveform
    }

    private static func sampleLines(_ peaks: [Float]) -> [(index: Int, x: CGFloat, top: CGFloat, bottom: CGFloat)] {
        let step = (width - plotInset * 2) / CGFloat(max(1, peaks.count - 1))
        return peaks.enumerated().compactMap { index, peak in
            guard peak > 0 else { return nil }
            let halfHeight = CGFloat(peak) * (centerY - plotInset)
            return (index + 1, plotInset + CGFloat(index) * step, centerY - halfHeight, centerY + halfHeight)
        }
    }

	private static func svg(_ peaks: [Float], detail: WaveformImageOptions.Detail) -> String {
		let coordinateLocale = Locale(identifier: "en_US_POSIX")
		func coordinate(_ value: CGFloat) -> String {
			String(format: "%.2f", locale: coordinateLocale, Double(value))
		}
		let lines = sampleLines(peaks).map { sample in
			let x = coordinate(sample.x)
			return """
			\t<line id="sample-\(sample.index)" x1="\(x)" y1="\(coordinate(sample.top))" x2="\(x)" y2="\(coordinate(sample.bottom))" />
			"""
		}.joined(separator: "\n")
		return """
		<svg xmlns="http://www.w3.org/2000/svg" width="\(widthInches)in" height="\(heightInches)in" viewBox="0 0 \(Int(width)) \(Int(height))">
		<title>Audio waveform</title>
		<desc>Vertical lines show audio peaks over the selected passage, from left to right. Silent sections have only the centerline.</desc>

		<style>
		\t.waveform {
		\t\tstroke: gray;
		\t\tstroke-width: \(detail.strokeWidth);
		\t\tstroke-linecap: round;
		\t}

		\t.centerline {
		\t\tstroke: black;
		\t\tstroke-width: \(Int(centerlineWidth));
		\t\tstroke-linecap: round;
		\t}
		</style>

		<!-- Solid white background -->
		<rect id="background" x="0" y="0" width="\(Int(width))" height="\(Int(height))" fill="white" />

		<!-- Peak samples in time order. Gaps in the numbering mark silent samples. -->
		<g id="waveform-samples" class="waveform">
		\(lines)
		</g>

		<!-- Draw the centerline last so it stays black where the strokes meet. -->
		<line id="centerline" class="centerline" x1="\(coordinate(plotInset))" y1="\(Int(centerY))" x2="\(coordinate(width - plotInset))" y2="\(Int(centerY))" />

		<!-- Add braille here. The blank band runs from y=\(Int(brailleBandTop)) to y=\(Int(height - pageMargin)). -->
		</svg>

		"""
	}

	private static func writePNG(_ peaks: [Float], detail: WaveformImageOptions.Detail, to url: URL) throws {
		let scale = CGFloat(dpi) / unitsPerInch
        guard let context = CGContext(data: nil, width: Int((width * scale).rounded()),
                                      height: Int((height * scale).rounded()), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw ExportError.cannotEncode }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
		context.setLineWidth(CGFloat(detail.strokeWidth))
        context.setLineCap(.round)
        context.setStrokeColor(gray: waveformGray, alpha: 1)
        for sample in sampleLines(peaks) {
            context.move(to: CGPoint(x: sample.x, y: sample.top))
            context.addLine(to: CGPoint(x: sample.x, y: sample.bottom))
        }
        context.strokePath()
		context.setLineWidth(centerlineWidth)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.move(to: CGPoint(x: plotInset, y: centerY))
        context.addLine(to: CGPoint(x: width - plotInset, y: centerY))
        context.strokePath()

        guard let image = context.makeImage(),
              let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ExportError.cannotEncode }
        CGImageDestinationAddImage(output, image, [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw ExportError.cannotEncode }
    }
}
