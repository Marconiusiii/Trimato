import AVFoundation
import CoreImage
import ImageIO
import AppKit
import UniformTypeIdentifiers

nonisolated enum StillImageRenderer {
	private static func checkSize(_ size: CGSize) throws {
		guard (1...16384).contains(size.width), (1...16384).contains(size.height),
			ceil(size.width) * ceil(size.height) <= 100_000_000 else {
			throw MediaSourceError.unreadable("Choose an image up to 100 megapixels with no side longer than 16,384 pixels.")
		}
	}

	static func decode(_ url: URL) throws -> CIImage {
		try Task.checkCancellation()
		let error = MediaSourceError.unreadable("Could not open \(url.lastPathComponent). Save a copy as PNG or TIFF and import the copy.")
		if url.pathExtension.lowercased() == "pdf" || (url.pathExtension.isEmpty && (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) == .pdf) {
			guard let document = CGPDFDocument(url as CFURL), document.isUnlocked,
				let page = document.page(at: 1) else { throw error }
			var size = page.getBoxRect(.cropBox).size
			if page.rotationAngle % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
			try checkSize(size)
			guard let bitmap = CGContext(data: nil, width: Int(ceil(size.width)), height: Int(ceil(size.height)),
				bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
				bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw error }
			bitmap.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
			bitmap.drawPDFPage(page)
			guard let image = bitmap.makeImage() else { throw error }
			return CIImage(cgImage: image)
		}

		if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 {
			// Keep the primary still in HEIF containers and the first frame of animations.
			let index = CGImageSourceGetPrimaryImageIndex(source)
			guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
				let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
				let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { throw error }
			try checkSize(CGSize(width: width, height: height))
			if let image = CGImageSourceCreateImageAtIndex(source, index, nil) {
				try checkSize(CGSize(width: image.width, height: image.height))
				let orientation = properties[kCGImagePropertyOrientation] as? Int32 ?? 1
				return CIImage(cgImage: image).oriented(forExifOrientation: orientation)
			}
			if let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
				try checkSize(image.extent.size)
				return image
			}
			throw error
		}

		// AppKit also supplies image representations such as SVG outside Image I/O.
		guard MediaSelection.isImage(url), let representation = NSImage(contentsOf: url) else { throw error }
		try checkSize(representation.size)
		// A nil reference context can silently use the display's backing scale.
		guard let reference = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
			bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
			let image = representation.cgImage(forProposedRect: nil,
				context: NSGraphicsContext(cgContext: reference, flipped: false), hints: nil) else { throw error }
		try checkSize(CGSize(width: image.width, height: image.height))
		return CIImage(cgImage: image)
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
