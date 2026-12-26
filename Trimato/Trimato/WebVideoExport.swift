import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum WebVideoMarkup {
    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
    static func fragment(title: String, captions: Bool, language: String, languageName: String) -> String {
        let track = captions ? "\n    <track kind=\"captions\" src=\"captions.vtt\" srclang=\"\(escape(language))\" label=\"\(escape(languageName))\" default>" : ""
        return """
        <figure>
          <figcaption>\(escape(title))</figcaption>
          <video controls playsinline preload="metadata" poster="poster.png" style="max-width: 100%; height: auto;">
            <source src="video.mp4" type="video/mp4">\(track)
            <p>Your browser does not support HTML video.</p>
          </video>
          <p><a href="video.mp4">Download \(escape(title)).</a></p>
        </figure>
        """
    }
}

nonisolated enum ProjectFrameExporter {
    static func png(project: TrimatoProject, mediaURLs: [UUID: URL], at time: ProjectTime, captions: Bool) async throws -> Data {
        guard time >= .zero, time < project.duration else {
            throw MediaFileHandlingError(message: "Move the playhead to a frame inside the project, then export again.")
        }
        var picture = project
        for index in picture.tracks.indices where picture.tracks[index].kind == .captions { picture.tracks[index].captionCues = [] }
        let result = try await ProjectCompositionBuilder.build(project: picture, mediaURLs: mediaURLs,
            purpose: .finalExport, preserveHDR: false, audioMode: .highQualityStereo)
        defer { for url in result.temporaryMediaURLs { ProxyMediaManager.removeProxy(at: url) } }
        let generator = AVAssetImageGenerator(asset: result.composition)
        generator.videoComposition = result.videoComposition
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let generated = try await withTaskCancellationHandler {
            try await generator.image(at: time.cmTime)
        } onCancel: { generator.cancelAllCGImageGeneration() }
        try Task.checkCancellation()
        let image = generated.image
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: bounds)
        if captions {
            for cue in project.captionTrack?.captionCues ?? [] where cue.start <= time && cue.end > time {
                var definition = GeneratorDefinition()
                definition.kind = .text
                definition.width = image.width
                definition.height = image.height
                definition.textSettings.apply(.caption)
                definition.textSettings.text = cue.text
                context.draw(try TextGeneratorRenderer.image(definition), in: bounds)
            }
        }
        guard let output = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, output, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
