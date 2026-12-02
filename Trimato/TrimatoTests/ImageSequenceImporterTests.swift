import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Trimato

@MainActor struct ImageSequenceImporterTests {
	@Test func importsNumericFramesAsOneSilentVideoAndReopens() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let source = root.appendingPathComponent("Animation")
		try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
		let frame10 = try frame("frame10.png", in: source, color: [0, 1, 0, 1])
		let frame2 = try frame("frame2.png", in: source, color: [1, 0, 0, 1])
		let frame11 = try frame("frame11.png", in: source, color: [1, 1, 1, 0])
		try Data().write(to: source.appendingPathComponent("notes.txt"))
		#expect(try ImageSequenceImporter.sequence(at: [source]).frames.map(\.lastPathComponent) == ["frame2.png", "frame10.png", "frame11.png"])
		#expect(try ImageSequenceImporter.sequence(at: [frame11, frame10, frame2]).frames == [frame2, frame10, frame11])
		let projectFolder = root.appendingPathComponent("Project")
		let clips = projectFolder.appendingPathComponent("Clips")
		try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
		let movie = clips.appendingPathComponent("Animation.mov")
		var record = try await ImageSequenceImporter.render(selection: [source], frameRate: 12, to: movie)
		#expect(record.name == "Animation")
		#expect(record.duration == ProjectTime(seconds: 0.25))
		#expect(record.mediaKind == .video)
		let media = AVURLAsset(url: movie)
		#expect(ProjectTime(try await media.load(.duration)) == record.duration)
		#expect(try await media.loadTracks(withMediaType: .audio).isEmpty)
		let track = try #require(try await media.loadTracks(withMediaType: .video).first)
		#expect(try await track.load(.nominalFrameRate) == 12)
		let images = AVAssetImageGenerator(asset: media)
		images.requestedTimeToleranceBefore = .zero
		images.requestedTimeToleranceAfter = .zero
		let first = try await images.image(at: CMTime(value: 0, timescale: 12)).image
		let second = try await images.image(at: CMTime(value: 1, timescale: 12)).image
		let third = try await images.image(at: CMTime(value: 2, timescale: 12)).image
		let firstRGB = try rgb(first), secondRGB = try rgb(second), thirdRGB = try rgb(third)
		#expect(firstRGB[0] > 200 && firstRGB[1] < 25)
		#expect(secondRGB[1] > 200 && secondRGB[0] < 25)
		#expect(thirdRGB.allSatisfy { $0 < 25 })

		record.projectRelativePath = MediaFileReference.relativePath(for: movie, in: projectFolder)
		#expect(record.projectRelativePath == "Clips/Animation.mov")
		var project = TrimatoProject()
		project.media = [record]
		let id = try project.append(asset: record)
		let package = try ProjectDocument.packageWrapper(for: project)
		let projectURL = projectFolder.appendingPathComponent("Animation.trimato")
		try package.write(to: projectURL, options: .atomic, originalContentsURL: nil)
		let relocated = root.appendingPathComponent("Relocated")
		try FileManager.default.moveItem(at: projectFolder, to: relocated)
		let reopened = try ProjectDocument.decodeProject(from: FileWrapper(url: relocated.appendingPathComponent("Animation.trimato")))
		let saved = try #require(reopened.asset(id: record.id))
		let resolved = try #require(MediaFileAccess.resolve(saved, folder: relocated))
		#expect(resolved.lastPathComponent == "Animation.mov")
		#expect(reopened.timelineClip(id: id)?.duration == record.duration)
		#expect(FileManager.default.fileExists(atPath: frame2.path))
	}

	@Test func mismatchedFramesAndCancellationLeaveNoMovie() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let first = try frame("frame1.png", in: root, color: [1, 0, 0, 1])
		let second = try frame("frame2.png", in: root, width: 80, color: [0, 1, 0, 1])
		let output = root.appendingPathComponent("sequence.mov")
		await #expect(throws: MediaFileHandlingError.self) {
			try await ImageSequenceImporter.render(selection: [first, second], frameRate: 30, to: output)
		}
		#expect(!FileManager.default.fileExists(atPath: output.path))
		let task = Task {
			withUnsafeCurrentTask { $0?.cancel() }
			return try await ImageSequenceImporter.render(selection: [first], frameRate: 30, to: output)
		}
		await #expect(throws: CancellationError.self) { try await task.value }
		#expect(!FileManager.default.fileExists(atPath: output.path))
		#expect(FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path))
	}

	private func makeDirectory() throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
		return url
	}

	private func frame(_ name: String, in directory: URL, width: Int = 64, color: [CGFloat]) throws -> URL {
		let context = try #require(CGContext(data: nil, width: width, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
			space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		context.setFillColor(try #require(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: color)))
		context.fill(CGRect(x: 0, y: 0, width: width, height: 48))
		let url = directory.appendingPathComponent(name)
		let png = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
		CGImageDestinationAddImage(png, try #require(context.makeImage()), nil)
		try #require(CGImageDestinationFinalize(png))
		return url
	}

	private func rgb(_ image: CGImage) throws -> [UInt8] {
		let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
			space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
		context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
		let data = try #require(context.data)
		return (0..<3).map { data.load(fromByteOffset: $0, as: UInt8.self) }
	}
}
