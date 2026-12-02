import AVFoundation
import CoreImage
import Foundation

nonisolated enum ImageSequenceImporter {
	struct Sequence {
		let name: String
		let frames: [URL]
	}

	static func loopCount(from text: String) -> Int? {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal }),
			  let count = Int(trimmed.compactMap(\.wholeNumberValue).map(String.init).joined()), count > 0 else { return nil }
		return count
	}

	static func sequence(at urls: [URL]) throws -> Sequence {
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
			throw MediaFileHandlingError(message: "Choose JPEG, PNG, or HEIF images for the sequence.")
		}
		let frames = images.sorted { first, second in
			let order = first.lastPathComponent.compare(second.lastPathComponent, options: [.numeric, .caseInsensitive],
				locale: Locale(identifier: "en_US_POSIX"))
			return order == .orderedSame ? first.path < second.path : order == .orderedAscending
		}
		let name = folder?.lastPathComponent ?? frames[0].deletingPathExtension().lastPathComponent
		return Sequence(name: name, frames: frames)
	}

	@concurrent static func render(selection: [URL], frameRate: Double, loopCount: Int = 1, preserveTransparency: Bool, to temporaryMovie: URL,
								   progress: @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> MediaAssetRecord {
		guard frameRate.isFinite, (1...240).contains(frameRate) else {
			throw MediaFileHandlingError(message: "Choose a frame rate from 1 to 240 frames per second.")
		}
		try Task.checkCancellation()
		let scoped = selection.filter { $0.startAccessingSecurityScopedResource() }
		defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
		let sequence = try sequence(at: selection)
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
			await progress(1)
			let duration = ProjectTime(end)
			return MediaAssetRecord(name: sequence.name, originalPath: temporaryMovie.path, duration: duration,
				naturalWidth: width, naturalHeight: height, frameRate: 1 / interval.seconds, hasAudio: false,
				sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
				playbackMode: .nativePassthrough)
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
