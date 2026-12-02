import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Trimato

@MainActor struct ImageSequenceImporterTests {
	@Test func loopCountAcceptsPositiveWholeNumbers() {
		#expect(ImageSequenceImporter.loopCount(from: "1") == 1)
		#expect(ImageSequenceImporter.loopCount(from: " 12 ") == 12)
		#expect(ImageSequenceImporter.loopCount(from: "٣") == 3)
		for invalid in ["", "0", "-2", "1.5", "2x", "999999999999999999999"] {
			#expect(ImageSequenceImporter.loopCount(from: invalid) == nil)
		}
	}

	@Test func repeatsFramesAndAlphaAtTheRequestedRate() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let first = try frame("frame2.png", in: root, color: [1, 0, 0, 1])
		let second = try frame("frame10.png", in: root, color: [0, 1, 0, 0.5])
		let third = try frame("frame11.png", in: root, color: [0, 0, 1, 0])
		let movie = root.appendingPathComponent("Repeated.mov")
		let imported = try await ImageSequenceImporter.render(ImageSequenceImporter.sequence(at: [third, second, first]), frameRate: 12,
			loopCount: 3, preserveTransparency: true, to: movie)
		#expect(imported.duration == ProjectTime(seconds: 0.75))
		let asset = AVURLAsset(url: movie)
		#expect(ProjectTime(try await asset.load(.duration)) == imported.duration)
		let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
		#expect(try await track.load(.nominalFrameRate) == 12)
		#expect(try await alphas(in: movie) == [255, 128, 0, 255, 128, 0, 255, 128, 0])
	}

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
		let projectURL = projectFolder.appendingPathComponent("Animation.trimato")
		let document = ProjectDocument()
		let controller = ProjectController(document: document)
		let coordinator = ProjectWindowSaveCoordinator(projectDocument: document)
		coordinator.autoSaveAllowed = { false }
		let nativeDocument = NSDocument()
		nativeDocument.fileURL = projectURL
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
			styleMask: [.titled], backing: .buffered, defer: true)
		window.isReleasedWhenClosed = false
		let windowController = NSWindowController(window: window)
		nativeDocument.addWindowController(windowController)
		NSDocumentController.shared.addDocument(nativeDocument)
		defer {
			nativeDocument.removeWindowController(windowController)
			NSDocumentController.shared.removeDocument(nativeDocument)
			window.close()
		}
		coordinator.attach(to: window)
		controller.installSaveCoordinator(coordinator)
		try #require(coordinator.projectURL == projectURL)
		let selected = try await ImageSequenceImporter.importSelection(at: [source])
		let record = try await controller.storeImageSequence(selected, frameRate: 12, loopCount: 1,
			preserveTransparency: false, in: clips, projectURL: projectURL)
		#expect(!window.isVisible && !window.isKeyWindow)
		let movie = URL(fileURLWithPath: record.originalPath)
		#expect(record.name == "Animation")
		#expect(record.duration == ProjectTime(seconds: 0.25))
		#expect(record.mediaKind == .video)
		let media = AVURLAsset(url: movie)
		#expect(ProjectTime(try await media.load(.duration)) == record.duration)
		#expect(try await media.loadTracks(withMediaType: .audio).isEmpty)
		let track = try #require(try await media.loadTracks(withMediaType: .video).first)
		#expect(try await !track.load(.mediaCharacteristics).contains(.containsAlphaChannel))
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

		#expect(record.projectRelativePath == "Clips/Animation.mov")
		var project = controller.project
		#expect(project.media.map(\.id) == [record.id])
		let id = try project.append(asset: record)
		let package = try ProjectDocument.packageWrapper(for: project)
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

	@Test func oneNumberedFrameFindsOnlyItsMatchingSequence() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let last = try frame("shot4-010-final.png", in: root, color: [1, 0, 0, 1])
		let first = try frame("shot4-002-final.png", in: root, color: [0, 1, 0, 1])
		_ = try frame("shot4-003-draft.png", in: root, color: [0, 0, 1, 1])
		_ = try frame("shot5-003-final.png", in: root, color: [0, 0, 1, 1])
		let selection = try await ImageSequenceImporter.importSelection(at: [last])
		#expect(selection.frames.map(\.lastPathComponent) == [first, last].map(\.lastPathComponent))
		let authorized = try await ImageSequenceImporter.importSelection(at: [last], authorizedFolder: root)
		#expect(authorized.frames.map(\.lastPathComponent) == selection.frames.map(\.lastPathComponent))
		#expect(authorized.accessURLs.contains(root))
		let wrongFolder = root.appendingPathComponent("Other", isDirectory: true)
		try FileManager.default.createDirectory(at: wrongFolder, withIntermediateDirectories: false)
		await #expect(throws: MediaFileHandlingError.self) {
			try await ImageSequenceImporter.importSelection(at: [last], authorizedFolder: wrongFolder)
		}
		try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: first.path)
		do {
			_ = try await ImageSequenceImporter.importSelection(at: [last])
			Issue.record("Unavailable sibling was silently accepted or skipped")
		} catch ImageSequenceImporter.SelectionError.folderAccessRequired(let folder) {
			#expect(folder.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
		}
		try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: first.path)
		let movie = root.appendingPathComponent("Selected.mov")
		let imported = try await ImageSequenceImporter.render(selection, frameRate: 12, loopCount: 2,
			preserveTransparency: false, to: movie)
		#expect(imported.duration == ProjectTime(CMTime(value: 4, timescale: 12)))
	}

	@Test(arguments: [true, false])
	func usesChosenTransparencyInPreviewAndExportAfterReopening(preserveTransparency: Bool) async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let foreground = try [1.0, 0.5, 0].enumerated().map { index, alpha in
			try frame("red\(index).png", in: root, color: [1, 0, 0, alpha])
		}
		let blue = try frame("blue.png", in: root, color: [0, 0, 1, 1])
		let clips = root.appendingPathComponent("Clips")
		try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: false)
		let foregroundMovie = clips.appendingPathComponent("Overlay.mov")
		let backgroundMovie = clips.appendingPathComponent("Background.mov")
		var overlay = try await ImageSequenceImporter.render(ImageSequenceImporter.sequence(at: foreground), frameRate: 12,
			preserveTransparency: preserveTransparency, to: foregroundMovie)
		var background = try await ImageSequenceImporter.render(ImageSequenceImporter.sequence(at: [blue]), frameRate: 4,
			preserveTransparency: false, to: backgroundMovie)
		#expect(overlay.mediaKind == .video && !overlay.hasAudio && overlay.duration == background.duration)
		if preserveTransparency {
			#expect(try await alphas(in: foregroundMovie) == [255, 128, 0])
		}
		overlay.projectRelativePath = "Clips/Overlay.mov"
		background.projectRelativePath = "Clips/Background.mov"
		var project = TrimatoProject()
		project.format = ProjectFormat(mode: .custom, width: 64, height: 48, frameRate: 12)
		project.media = [background, overlay]
		project.tracks = [
			TimelineTrack(name: "Background", kind: .video, role: .primaryVideo,
				clips: [TimelineClip(assetID: background.id, name: background.name, segments: background.sourceEdit)]),
			TimelineTrack(name: "Overlay", kind: .video, role: .additional,
				clips: [TimelineClip(assetID: overlay.id, name: overlay.name, segments: overlay.sourceEdit)])
		]
		project.synchronizeTracksToLegacyTimeline()
		let projectURL = root.appendingPathComponent("Composite.trimato")
		try ProjectDocument.packageWrapper(for: project).write(to: projectURL, options: .atomic, originalContentsURL: nil)
		let reopened = try ProjectDocument.decodeProject(from: FileWrapper(url: projectURL))
		try await checkCuttingBoardPreview(of: overlay, in: reopened)
		let urls = try Dictionary(uniqueKeysWithValues: reopened.media.map { asset in
			(asset.id, try #require(MediaFileAccess.resolve(asset, folder: root)))
		})
		let preview = try await ProjectCompositionBuilder.build(project: reopened, mediaURLs: urls, preserveHDR: false)
		defer { preview.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) } }
		let previewFrames = AVAssetImageGenerator(asset: preview.composition)
		previewFrames.videoComposition = preview.videoComposition
		try await checkComposite(previewFrames, preserveTransparency: preserveTransparency)

		let export = root.appendingPathComponent("Composite.mp4")
		try await ProjectExporter.export(project: reopened, mediaURLs: urls, format: .h264MP4, to: export,
			progress: { _ in }, preserveHDR: false)
		try await checkComposite(AVAssetImageGenerator(asset: AVURLAsset(url: export)),
			preserveTransparency: preserveTransparency)
	}

	@Test func mismatchedFramesAndCancellationLeaveNoMovie() async throws {
		let root = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: root) }
		let first = try frame("frame1.png", in: root, color: [1, 0, 0, 1])
		let second = try frame("frame2.png", in: root, width: 80, color: [0, 1, 0, 1])
		let output = root.appendingPathComponent("sequence.mov")
		await #expect(throws: MediaFileHandlingError.self) {
			try await ImageSequenceImporter.render(ImageSequenceImporter.sequence(at: [first, second]), frameRate: 30,
				preserveTransparency: true, to: output)
		}
		#expect(!FileManager.default.fileExists(atPath: output.path))
		let task = Task {
			withUnsafeCurrentTask { $0?.cancel() }
			return try await ImageSequenceImporter.render(ImageSequenceImporter.sequence(at: [first]), frameRate: 30,
				preserveTransparency: true, to: output)
		}
		await #expect(throws: CancellationError.self) { try await task.value }
		#expect(!FileManager.default.fileExists(atPath: output.path))
		#expect(FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path))
	}

	private func checkCuttingBoardPreview(of record: MediaAssetRecord, in project: TrimatoProject) async throws {
		let controller = ProjectController(document: ProjectDocument(project: project))
		let selection = EditorSelection.asset(record.id)
		let saved = try #require(controller.asset(for: selection))
		let segments = try #require(controller.segments(for: selection))
		let source = try #require(try await controller.preparedMediaSource(for: saved))
		let opening = try ClipEditorOpeningConfiguration.make(segments: segments,
			sourceDuration: saved.duration, restoresSelection: false)
		let player = VideoPlayerViewModel(announcementHandler: { _ in })
		defer { player.closeMedia() }
		let host = NSHostingView(rootView: ContentView(viewModel: player, editorHeading: "Video Cutting Board", compact: true)
			.environment(\.accessibilityEnabled, true))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
			styleMask: [.titled], backing: .buffered, defer: true)
		window.isReleasedWhenClosed = false
		window.contentView = host
		defer { window.close() }
		func surface(in view: NSView) -> PlayerNSView? {
			(view as? PlayerNSView) ?? view.subviews.lazy.compactMap(surface(in:)).first
		}
		player.load(url: source.originalURL, sourceSegments: opening.playbackSegments, preparedSource: source,
			initialInMarker: opening.inMarker, initialOutMarker: opening.outMarker, audioOnly: false)
		for _ in 0..<500 {
			host.layoutSubtreeIfNeeded()
			if surface(in: host)?.playerLayer.isReadyForDisplay == true { break }
			try await Task.sleep(for: .milliseconds(10))
		}
		#expect(player.mediaOpenErrorMessage == nil)
		try #require(player.hasMedia && player.hasVideo && player.player.currentItem?.status == .readyToPlay)
		let view = try #require(surface(in: host))
		#expect(!view.playerLayer.frame.isEmpty && view.playerLayer.isReadyForDisplay)
		#expect(view.isAccessibilityElement() && view.accessibilityRole() == .image)
		#expect(view.accessibilityLabel() == "Video frame" && view.accessibilityIdentifier() == "trimato.cutting-board.frame")
		#expect(!window.isVisible && !window.isKeyWindow && player.player.rate == 0)
		let item = try #require(player.player.currentItem)
		let frames = AVAssetImageGenerator(asset: item.asset)
		frames.videoComposition = item.videoComposition
		let first = try await frames.image(at: .zero).image
		let color = try rgb(first)
		#expect(color[0] > 200 && color[1] < 35 && color[2] < 35)
	}

	private func alphas(in url: URL) async throws -> [UInt8] {
		let asset = AVURLAsset(url: url)
		let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
		try #require(try await track.load(.mediaCharacteristics).contains(.containsAlphaChannel))
		let reader = try AVAssetReader(asset: asset)
		let frames = AVAssetReaderTrackOutput(track: track,
			outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
		try #require(reader.canAdd(frames))
		reader.add(frames)
		try #require(reader.startReading())
		var result: [UInt8] = []
		while let sample = frames.copyNextSampleBuffer() {
			let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
			CVPixelBufferLockBaseAddress(buffer, .readOnly)
			defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
			let base = try #require(CVPixelBufferGetBaseAddress(buffer))
			result.append(base.load(fromByteOffset: 3, as: UInt8.self))
		}
		try #require(reader.status == .completed)
		return result
	}

	private func checkComposite(_ frames: AVAssetImageGenerator, preserveTransparency: Bool) async throws {
		frames.requestedTimeToleranceBefore = .zero
		frames.requestedTimeToleranceAfter = .zero
		let opaque = try rgb(try await frames.image(at: CMTime(value: 0, timescale: 12)).image)
		let partial = try rgb(try await frames.image(at: CMTime(value: 1, timescale: 12)).image)
		let clear = try rgb(try await frames.image(at: CMTime(value: 2, timescale: 12)).image)
		#expect(opaque[0] > 200 && opaque[2] < 35)
		#expect(partial[0] > 75 && partial[1] < 35)
		if preserveTransparency {
			#expect(partial[2] > 75)
			#expect(clear[0] < 35 && clear[2] > 200)
		} else {
			#expect(partial[2] < 35)
			#expect(clear.allSatisfy { $0 < 25 })
		}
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
