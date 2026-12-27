import AVFoundation
import CoreImage
import Foundation

nonisolated enum ImageSequenceImporter {
	struct Sequence: Sendable {
		let name: String
		let frames: [URL]
		let accessURLs: [URL]
	}

	enum SelectionError: Error {
		case folderAccessRequired(URL)
	}

	private struct FramePattern: Equatable {
		let prefix: String
		let suffix: String
		let fileExtension: String

		init?(_ url: URL) {
			let stem = url.deletingPathExtension().lastPathComponent
			guard let number = stem.range(of: #"[0-9]+(?=[^0-9]*$)"#, options: .regularExpression) else { return nil }
			prefix = String(stem[..<number.lowerBound])
			suffix = String(stem[number.upperBound...])
			fileExtension = url.pathExtension.lowercased()
		}
	}

	static func loopCount(from text: String) -> Int? {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal }),
			  let count = Int(trimmed.compactMap(\.wholeNumberValue).map(String.init).joined()), count > 0 else { return nil }
		return count
	}

	static func sequence(at urls: [URL]) throws -> Sequence {
		let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
		defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
		let directories = try urls.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
		let folder = directories.first
		guard directories.isEmpty || urls.count == 1 else {
			throw MediaFileHandlingError(message: "Choose one folder or select the images for one sequence.")
		}
		let candidates: [URL]
		if let folder {
			candidates = try FileManager.default.contentsOfDirectory(at: folder,
				includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
		} else {
			candidates = urls
		}
		let images = try candidates.filter { url in
			try Task.checkCancellation()
			guard MediaSelection.isImage(url) else { return false }
			return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
		}
		guard !images.isEmpty, folder != nil || images.count == candidates.count else {
			throw MediaFileHandlingError(message: "Choose a folder or a frame from an image sequence your Mac can open.")
		}
		let frames = ordered(images)
		let name = folder?.lastPathComponent ?? frames[0].deletingPathExtension().lastPathComponent
		return Sequence(name: name, frames: frames, accessURLs: urls)
	}

	@concurrent static func importSelection(at urls: [URL], authorizedFolder: URL? = nil) async throws -> Sequence {
		guard urls.count == 1, let selected = urls.first, MediaSelection.isImage(selected),
			  let pattern = FramePattern(selected) else { return try sequence(at: urls) }
		let selectedScope = selected.startAccessingSecurityScopedResource()
		defer { if selectedScope { selected.stopAccessingSecurityScopedResource() } }
		guard try selected.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
			return try sequence(at: urls)
		}
		let parent = selected.deletingLastPathComponent()
		let folder = authorizedFolder ?? parent
		guard folder.resolvingSymlinksInPath().standardizedFileURL.path == parent.resolvingSymlinksInPath().standardizedFileURL.path else {
			throw MediaFileHandlingError(message: "Choose the folder containing \(selected.lastPathComponent).")
		}
		let folderScope = folder.startAccessingSecurityScopedResource()
		defer { if folderScope { folder.stopAccessingSecurityScopedResource() } }
		do {
			let contents = try FileManager.default.contentsOfDirectory(at: folder,
				includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
			let frames = try contents.filter { url in
				try Task.checkCancellation()
				guard FramePattern(url) == pattern,
					  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return false }
				// Directory listings can be readable even when the sandbox denies the individual files.
				try FileHandle(forReadingFrom: url).close()
				return true
			}
			guard !frames.isEmpty else {
				throw MediaFileHandlingError(message: "No matching frames were found. Choose the image sequence folder or select its frames.")
			}
			let name = (pattern.prefix + pattern.suffix).trimmingCharacters(in: CharacterSet(charactersIn: " -_."))
			let accessURLs = authorizedFolder.map { [selected, $0] } ?? [selected]
			return Sequence(name: name.isEmpty ? folder.lastPathComponent : name, frames: ordered(frames), accessURLs: accessURLs)
		} catch {
			if authorizedFolder == nil, permissionDenied(error) { throw SelectionError.folderAccessRequired(parent) }
			throw error
		}
	}

	private static func permissionDenied(_ error: Error) -> Bool {
		let error = error as NSError
		if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError { return true }
		if error.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(error.code) { return true }
		return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(permissionDenied) ?? false
	}

	private static func ordered(_ images: [URL]) -> [URL] {
		images.sorted { first, second in
			let order = first.lastPathComponent.compare(second.lastPathComponent, options: [.numeric, .caseInsensitive],
				locale: Locale(identifier: "en_US_POSIX"))
			return order == .orderedSame ? first.path < second.path : order == .orderedAscending
		}
	}

	@concurrent static func render(_ sequence: Sequence, frameRate: Double, loopCount: Int = 1, preserveTransparency: Bool, to temporaryMovie: URL,
								   progress: @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> MediaAssetRecord {
		guard frameRate.isFinite, (1...240).contains(frameRate) else {
			throw MediaFileHandlingError(message: "Choose a frame rate from 1 to 240 frames per second.")
		}
		try Task.checkCancellation()
		let scoped = sequence.accessURLs.filter { $0.startAccessingSecurityScopedResource() }
		defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
		let (frameCount, overflow) = sequence.frames.count.multipliedReportingOverflow(by: loopCount)
		let interval = CMTime(seconds: 1 / frameRate, preferredTimescale: 600_000)
		guard loopCount > 0, !overflow, Int64(frameCount) <= Int64.max / interval.value else {
			throw MediaFileHandlingError(message: "Choose a whole-number loop count of 1 or more that fits the sequence.")
		}
		let first = try decode(sequence.frames[0])
		let size = first.extent.size
		guard (2...8192).contains(size.width), (2...8192).contains(size.height) else {
			throw MediaFileHandlingError(message: "Use frames between 2 and 8192 pixels in each dimension.")
		}
		let width = Int(size.width) + Int(size.width) % 2
		let height = Int(size.height) + Int(size.height) % 2
		func time(for index: Int) -> CMTime {
			CMTime(value: Int64(index) * interval.value, timescale: interval.timescale)
		}
		let end = time(for: frameCount)
		if loopCount > 1 {
			try ProjectRenderMediaManager.requireAvailableSpace(in: temporaryMovie.deletingLastPathComponent(),
				duration: end.seconds, width: width, height: height, hasVideo: true, frameRate: frameRate,
				hasAlpha: preserveTransparency)
		}
		let writer = try AVAssetWriter(outputURL: temporaryMovie, fileType: .mov)
		let codec: AVVideoCodecType = preserveTransparency ? .proRes4444 : .h264
		let settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: width,
			AVVideoHeightKey: height, AVVideoColorPropertiesKey: VideoColorPolicy.sdr.properties]
		guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw writingError(writer) }
		let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
		let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey as String: width,
			kCVPixelBufferHeightKey as String: height,
			kCVPixelBufferIOSurfacePropertiesKey as String: [:]
		])
		guard writer.canAdd(input) else { throw writingError(writer) }
		writer.add(input)
		do {
			guard writer.startWriting() else { throw writingError(writer) }
			writer.startSession(atSourceTime: .zero)
			let bounds = CGRect(x: 0, y: 0, width: width, height: height)
			let background = CIImage(color: preserveTransparency ? .clear : .black).cropped(to: bounds)
			let context = CIContext(options: [.cacheIntermediates: false])
			let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
			var lastProgress = ContinuousClock.now
			for index in 0..<frameCount {
				let frameIndex = index % sequence.frames.count
				let url = sequence.frames[frameIndex]
				let deadline = ContinuousClock.now + .seconds(30)
				while !input.isReadyForMoreMediaData {
					guard writer.status == .writing, ContinuousClock.now < deadline else { throw writingError(writer) }
					try await Task.sleep(for: .milliseconds(5))
				}
				try Task.checkCancellation()
				try autoreleasepool {
					let image = frameIndex == 0 ? first : try decode(url)
					guard image.extent.size == size else {
						throw MediaFileHandlingError(message: "\(url.lastPathComponent) has different dimensions. Choose frames that are all the same size.")
					}
					guard let pool = pixels.pixelBufferPool else { throw writingError(writer) }
					var buffer: CVPixelBuffer?
					guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
						  let buffer else { throw writingError(writer) }
					let aligned = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
					context.render(aligned.composited(over: background), to: buffer, bounds: bounds, colorSpace: colorSpace)
					CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
					CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
					CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
					if preserveTransparency {
						CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey,
							kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .shouldPropagate)
					}
					guard pixels.append(buffer, withPresentationTime: time(for: index)) else { throw writingError(writer) }
				}
				if lastProgress.duration(to: .now) >= .milliseconds(200) {
					lastProgress = .now
					await progress(0.95 * Double(index + 1) / Double(frameCount))
				}
			}
			try Task.checkCancellation()
			writer.endSession(atSourceTime: end)
			input.markAsFinished()
			await writer.finishWriting()
			try Task.checkCancellation()
			guard writer.status == .completed else { throw writingError(writer) }
			let movie = AVURLAsset(url: temporaryMovie)
			guard try await movie.load(.isPlayable),
				  let picture = try await movie.loadTracks(withMediaType: .video).first,
				  try await picture.load(.timeRange).duration > .zero else {
				throw MediaFileHandlingError(message: "The imported movie has no playable video. Try another image sequence.")
			}
			let duration = ProjectTime(end)
			var record = MediaAssetRecord(name: sequence.name, originalPath: temporaryMovie.path, duration: duration,
				naturalWidth: width, naturalHeight: height, frameRate: 1 / interval.seconds, hasAudio: false,
				sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
				playbackMode: .nativePassthrough)
			record.sourceFingerprint = try MediaCacheManager.sourceFingerprint(for: temporaryMovie)
			await progress(1)
			return record
		} catch {
			if writer.status == .writing { writer.cancelWriting() }
			try? FileManager.default.removeItem(at: temporaryMovie)
			throw error
		}
	}

	private static func decode(_ url: URL) throws -> CIImage {
		do { return try StillImageRenderer.decode(url) }
		catch is CancellationError { throw CancellationError() }
		catch {
			throw MediaFileHandlingError(message: "Could not read \(url.lastPathComponent). Replace it or choose another sequence.")
		}
	}

	private static func writingError(_ writer: AVAssetWriter) -> MediaFileHandlingError {
		MediaFileHandlingError(message: writer.error?.localizedDescription
			?? "Could not write the sequence as video. Try a lower frame rate or smaller images.")
	}
}
