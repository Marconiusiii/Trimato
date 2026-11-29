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

@MainActor
final class WaveformImageSavePanel {
    private let panel = NSSavePanel()
    private var format = WaveformImageFormat.svg

    init(baseName: String) {
        panel.title = "Export Waveform Image"
        panel.prompt = "Export"
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = "\(baseName).\(format.rawValue)"
        let accessory = NSHostingView(rootView: WaveformImageFormatPicker { [weak self] format in
            self?.selectFormat(format)
        }.editorAppearance())
        accessory.frame = NSRect(x: 0, y: 0, width: 330, height: 42)
        panel.accessoryView = accessory
    }

    private func selectFormat(_ format: WaveformImageFormat) {
        self.format = format
        panel.allowedContentTypes = [format.contentType]
        let name = panel.nameFieldStringValue as NSString
        panel.nameFieldStringValue = "\(name.deletingPathExtension).\(format.rawValue)"
    }

    func selection(parentWindow: NSWindow) async -> (url: URL, format: WaveformImageFormat)? {
        guard await panel.beginSheetModal(for: parentWindow) == .OK, let url = panel.url else { return nil }
        return (url, format)
    }
}

private struct WaveformImageFormatPicker: View {
    var formatChanged: (WaveformImageFormat) -> Void
    @State private var format = WaveformImageFormat.svg

    var body: some View {
        Picker("Format", selection: $format) {
            ForEach(WaveformImageFormat.allCases, id: \.self) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.menu)
        .padding(.horizontal)
        .onChange(of: format) { _, format in formatChanged(format) }
    }
}

nonisolated enum WaveformImageExporter {
    private static let width: CGFloat = 7 * 72
    private static let height: CGFloat = 2 * 72
    private static let dpi = 300
    private static let margin: CGFloat = 12
    private static let strokeWidth: CGFloat = 3.6
    private static let waveformGray: CGFloat = 128.0 / 255
    // Limit detail to about one sample per 1.5 mm at the intended print size.
    private static let peakCount = 116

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
    static func export(asset: AVAsset, sourceRanges: [CMTimeRange], protecting sourceURL: URL,
                       format: WaveformImageFormat, to destination: URL,
                       progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        try ExportFileCommit.protectSources([sourceURL], destination: destination)
        let waveform = try await analyze(asset: asset, sourceRanges: sourceRanges) {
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
            try svg(waveform.samples).write(to: staged, atomically: false, encoding: .utf8)
        case .png:
            try writePNG(waveform.samples, to: staged)
        }
        try ExportFileCommit.protectSources([sourceURL], destination: destination)
        try ExportFileCommit.commit(staged, to: destination)
    }

    static func analyze(asset: AVAsset, sourceRanges: [CMTimeRange],
                        progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> AudioWaveformData {
        guard !sourceRanges.isEmpty else { throw ExportError.noAudio }
        let selectedAudio = try await EditedCompositionBuilder.audioAsset(asset: asset, sourceRanges: sourceRanges)
        let waveform = try await AudioWaveformAnalyzer.analyze(asset: selectedAudio, maximumCount: peakCount, progress: progress)
        guard !waveform.samples.isEmpty else { throw ExportError.noAudio }
        return waveform
    }

    private static func contour(_ peaks: [Float]) -> [CGPoint] {
        let step = (width - margin * 2) / CGFloat(max(1, peaks.count - 1))
        let center = height / 2
        let amplitude = center - margin
        let top = peaks.enumerated().map { index, peak in
            CGPoint(x: margin + CGFloat(index) * step, y: center - CGFloat(peak) * amplitude)
        }
        return top + top.reversed().map { CGPoint(x: $0.x, y: height - $0.y) }
    }

    private static func svg(_ peaks: [Float]) -> String {
        let coordinateLocale = Locale(identifier: "en_US_POSIX")
        let points = contour(peaks).map { point in
            "      " + String(format: "%.3f,%.3f", locale: coordinateLocale, Double(point.x), Double(point.y))
        }.joined(separator: "\n")
        return """
        <svg xmlns="http://www.w3.org/2000/svg" width="7in" height="2in" viewBox="0 0 504 144">
          <title>Audio waveform</title>
          <desc>Audio intensity over the selected passage, from left to right.</desc>

          <style>
            .waveform {
              fill: none;
              stroke: gray;
              stroke-width: \(strokeWidth);
              stroke-linejoin: round;
            }

            .centerline {
              stroke: black;
              stroke-width: \(strokeWidth);
              stroke-linecap: round;
            }
          </style>

          <!-- Solid white background -->
          <rect id="background" x="0" y="0" width="504" height="144" fill="white" />

          <!-- Peak outline. Points run left to right above the line, then back below it. -->
          <polygon id="waveform-outline" class="waveform"
            points="
        \(points)
            " />

          <!-- Draw the centerline last so it stays black where the strokes meet. -->
          <line id="centerline" class="centerline" x1="12" y1="72" x2="492" y2="72" />
        </svg>

        """
    }

    private static func writePNG(_ peaks: [Float], to url: URL) throws {
        let scale = CGFloat(dpi) / 72
        guard let context = CGContext(data: nil, width: Int((width * scale).rounded()),
                                      height: Int((height * scale).rounded()), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw ExportError.cannotEncode }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(gray: waveformGray, alpha: 1)
        context.addLines(between: contour(peaks))
        context.closePath()
        context.strokePath()
        context.setStrokeColor(gray: 0, alpha: 1)
        context.move(to: CGPoint(x: margin, y: height / 2))
        context.addLine(to: CGPoint(x: width - margin, y: height / 2))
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
