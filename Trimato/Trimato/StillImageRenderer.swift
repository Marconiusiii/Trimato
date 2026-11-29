import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

nonisolated enum StillImageRenderer {
    static func decode(_ url: URL) throws -> CIImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              MediaSelection.imageTypes.contains(where: { type.conforms(to: $0) }),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 100_000_000,
              let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]), !image.extent.isEmpty else {
            throw MediaSourceError.unreadable("Could not open the image. Choose a JPEG, PNG, or HEIF image up to 100 megapixels.")
        }
        return image
    }

    static func importRecord(_ url: URL) throws -> MediaAssetRecord {
        let image = try decode(url)
        let duration = ProjectTime(seconds: 5)
        var record = MediaAssetRecord(name: url.deletingPathExtension().lastPathComponent, originalPath: url.path,
            bookmarkData: try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil),
            duration: duration, naturalWidth: Int(image.extent.width), naturalHeight: Int(image.extent.height),
            frameRate: 30, hasAudio: false,
            sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
            playbackMode: .nativePassthrough)
        record.image = ImageAppearance()
        return record
    }

    static func validate(seconds: Double, settings: ImageAppearance) throws {
        guard seconds.isFinite, (0.01...86400).contains(seconds), settings.isValid else {
            throw MediaSourceError.unreadable("Enter a duration from 0.01 to 86400 seconds and valid image settings.")
        }
    }

    @concurrent static func render(source: URL, settings: ImageAppearance, seconds: Double,
                                   width: Int, height: Int, frameRate: Double) async throws -> URL {
        try validate(seconds: seconds, settings: settings)
        guard (2...8192).contains(width), (2...8192).contains(height), frameRate.isFinite, frameRate > 0, frameRate <= 240 else {
            throw MediaSourceError.unreadable("Choose a project size up to 8192 pixels and a frame rate up to 240 frames per second.")
        }
        struct Recipe: Encodable { let settings: ImageAppearance; let seconds: Double; let width: Int; let height: Int; let frameRate: Double }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let recipe = try encoder.encode(Recipe(settings: settings, seconds: seconds, width: width, height: height, frameRate: frameRate))
        return try await RenderedMediaCache.shared.value(source: source, recipe: recipe) {
            let directory = try TemporaryMediaSession.directory(named: "TrimatoImages")
            let raw = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("rgba")
            let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            defer { try? FileManager.default.removeItem(at: raw) }
            try ProjectRenderMediaManager.requireAvailableSpace(in: directory, duration: seconds, width: width,
                height: height, hasVideo: true, frameRate: frameRate, hasAlpha: true)
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let image = settings.applyStill(try decode(source), rect: bounds)
            let context = CIContext(options: [.cacheIntermediates: false])
            var pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes { bytes in
                context.render(image, toBitmap: bytes.baseAddress!, rowBytes: width * 4, bounds: bounds,
                    format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            }
            try Task.checkCancellation()
            try pixels.write(to: raw)
            do {
                _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-nostdin", "-y",
                    "-stream_loop", "-1", "-f", "rawvideo", "-pixel_format", "rgba", "-video_size", "\(width)x\(height)",
                    "-framerate", String(frameRate), "-i", raw.path, "-t", String(seconds), "-an",
                    "-c:v", "prores_ks", "-profile:v", "4", "-pix_fmt", "yuva444p10le",
                    "-metadata:s:v:0", "alpha_mode=premultiplied", output.path], expectedDuration: seconds)
                try Task.checkCancellation()
                return output
            } catch { try? FileManager.default.removeItem(at: output); throw error }
        }
    }

    /// Expand stills into disposable media only in the render copy of a project.
    @concurrent static func prepare(project: TrimatoProject, urls: [UUID: URL]) async throws -> (TrimatoProject, [UUID: URL], [URL]) {
        var draft = project; var resolved = urls; var outputs: [URL] = []
        do {
            for ti in draft.tracks.indices where draft.tracks[ti].kind == .video {
                for ci in draft.tracks[ti].clips.indices {
                    let clip = draft.tracks[ti].clips[ci]
                    guard var record = project.asset(id: clip.assetID), let defaults = record.image else { continue }
                    guard let source = urls[record.id] else { throw ProjectCompositionError.missingMedia(record.name) }
                    let width = project.format.width ?? 1920, height = project.format.height ?? 1080
                    let seconds = max(record.duration.seconds, clip.segments.map { $0.sourceRange.end.seconds }.max() ?? 0)
                    let output = try await render(source: source, settings: clip.imageAppearance ?? defaults, seconds: seconds,
                        width: width, height: height, frameRate: project.format.frameRate ?? 30)
                    outputs.append(output)
                    record.id = UUID(); record.image = nil; record.naturalWidth = width; record.naturalHeight = height
                    record.duration = ProjectTime(seconds: seconds); record.playbackMode = .nativePassthrough
                    draft.media.append(record); resolved[record.id] = output
                    draft.tracks[ti].clips[ci].assetID = record.id
                    draft.tracks[ti].clips[ci].imageAppearance = clip.imageAppearance ?? defaults
                    if let index = draft.primaryTimeline.firstIndex(where: { $0.id == clip.id }) { draft.primaryTimeline[index].assetID = record.id }
                    if let index = draft.cutaways.firstIndex(where: { $0.id == clip.id }) { draft.cutaways[index].assetID = record.id }
                }
            }
            return (draft, resolved, outputs)
        } catch { outputs.forEach { try? FileManager.default.removeItem(at: $0) }; throw error }
    }
}
