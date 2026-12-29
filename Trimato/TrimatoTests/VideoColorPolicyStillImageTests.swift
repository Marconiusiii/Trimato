import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Trimato

/// Regression coverage for "Export Could Not Be Prepared" on projects with
/// imported photographs. Export preparation resolves the project's color
/// policy from the original media URLs, before still images are rendered into
/// movies. A still image can't be opened as an AVAsset, so probing it failed
/// export preparation even though playback (which renders images first) worked.
@MainActor
struct VideoColorPolicyStillImageTests {
	@Test(arguments: [UTType.jpeg, UTType.png])
	func stillImagesDoNotFailExportPreparation(type: UTType) async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let photo = try writeImage(named: "Photo", type: type, in: root)
		let record = try StillImageRenderer.importRecord(photo)
		#expect(record.image != nil)
		var project = TrimatoProject()
		project.media = [record]
		project.tracks = [TimelineTrack(name: "Video", kind: .video,
			clips: [TimelineClip(assetID: record.id, name: record.name, segments: record.sourceEdit)])]
		let urls = [record.id: photo]

		#expect(try await VideoColorPolicy.resolve(project: project, urls: urls, preserveHDR: true) == .sdr)
		#expect(try await VideoColorPolicy.resolve(project: project, urls: urls, preserveHDR: false) == .sdr)
	}

	@Test func hdrVideoAlongsideStillImagesStillResolvesToHLG() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let photo = try writeImage(named: "Photo", type: .jpeg, in: root)
		let image = try StillImageRenderer.importRecord(photo)
		let movie = try await writeMovie(named: "HLG", in: root, hlg: true)
		let movieRecord = videoRecord(name: "HLG")
		var project = TrimatoProject()
		project.media = [image, movieRecord]
		project.tracks = [TimelineTrack(name: "Video", kind: .video, clips: [
			TimelineClip(assetID: image.id, name: image.name, segments: image.sourceEdit),
			TimelineClip(assetID: movieRecord.id, name: movieRecord.name, segments: movieRecord.sourceEdit,
				timelineStart: ProjectTime(seconds: 5)),
		])]
		let urls = [image.id: photo, movieRecord.id: movie]

		#expect(try await VideoColorPolicy.resolve(asset: AVURLAsset(url: movie), preserveHDR: true) == .hlg)
		#expect(try await VideoColorPolicy.resolve(project: project, urls: urls, preserveHDR: true) == .hlg)
	}

	@Test func sdrVideoAlongsideStillImagesResolvesToSDR() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let photo = try writeImage(named: "Photo", type: .png, in: root)
		let image = try StillImageRenderer.importRecord(photo)
		let movie = try await writeMovie(named: "SDR", in: root, hlg: false)
		let movieRecord = videoRecord(name: "SDR")
		var project = TrimatoProject()
		project.media = [image, movieRecord]
		project.tracks = [TimelineTrack(name: "Video", kind: .video, clips: [
			TimelineClip(assetID: movieRecord.id, name: movieRecord.name, segments: movieRecord.sourceEdit),
			TimelineClip(assetID: image.id, name: image.name, segments: image.sourceEdit, timelineStart: ProjectTime(seconds: 1)),
		])]

		#expect(try await VideoColorPolicy.resolve(project: project, urls: [image.id: photo, movieRecord.id: movie],
			preserveHDR: true) == .sdr)
	}

	// MARK: - Fixtures

	private func makeDirectory() throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("trimato-still-color-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
		return url
	}

	/// Writes an 8-bit RGB image, matching an ordinary camera JPEG or converted PNG.
	private func writeImage(named name: String, type: UTType, in directory: URL) throws -> URL {
		let url = directory.appendingPathComponent(name).appendingPathExtension(for: type)
		let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
			space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
		context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
		context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
		let image = try #require(context.makeImage())
		let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
		CGImageDestinationAddImage(destination, image, nil)
		#expect(CGImageDestinationFinalize(destination))
		return url
	}

	private func writeMovie(named name: String, in directory: URL, hlg: Bool) async throws -> URL {
		let url = directory.appendingPathComponent(name).appendingPathExtension("mov")
		let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
		let color: [String: String] = hlg
			? [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
			   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
			   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
			: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
			   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
			   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
		let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
			AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
			AVVideoColorPropertiesKey: color,
		])
		input.expectsMediaDataInRealTime = false
		let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48,
		])
		writer.add(input)
		#expect(writer.startWriting())
		writer.startSession(atSourceTime: .zero)
		for frame in 0..<10 {
			while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
			var buffer: CVPixelBuffer?
			CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
			let pixels = try #require(buffer)
			CVPixelBufferLockBaseAddress(pixels, [])
			memset(CVPixelBufferGetBaseAddress(pixels), 0x80, CVPixelBufferGetDataSize(pixels))
			CVPixelBufferUnlockBaseAddress(pixels, [])
			#expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)))
		}
		input.markAsFinished()
		await writer.finishWriting()
		#expect(writer.status == .completed)
		return url
	}

	private func videoRecord(name: String) -> MediaAssetRecord {
		let duration = ProjectTime(seconds: 1)
		return MediaAssetRecord(name: name, originalPath: "", duration: duration, naturalWidth: 64, naturalHeight: 48,
			frameRate: 10, hasAudio: false,
			sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
			playbackMode: .nativePassthrough)
	}
}
