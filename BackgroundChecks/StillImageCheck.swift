import AppKit
import SwiftUI
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import Trimato

@MainActor final class MetadataWindow: NSWindow {
    var simulatesKeyWindow = false
    override var isKeyWindow: Bool { simulatesKeyWindow }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        sheetWindow.alphaValue = 0
        sheetWindow.ignoresMouseEvents = true
        super.beginSheet(sheetWindow, completionHandler: handler)
    }
}
struct SourceMetadataHost: View {
    @ObservedObject var controller: ProjectController
    @State private var selection: ProjectSourceItemID?
    var body: some View {
        ProjectSourceOutlineView(controller: controller, selection: $selection, openClipEditor: { _ in },
            requestNewFolder: {}, requestRenameFolder: { _ in }, requestDeleteAsset: { _ in },
			requestNewTrack: { _, _ in }, focusRequest: controller.projectSourceFocusRequest)
    }
}

@MainActor
final class GeneratorColorCheckState: ObservableObject {
    @Published var color: TextGeneratorColor
    init(color: TextGeneratorColor) { self.color = color }
}

struct GeneratorColorCheckHost: View {
    @ObservedObject var state: GeneratorColorCheckState
    @AppStorage(AppPreferenceKey.colorEntryFormat) private var format = ColorEntryFormat.rgb
    var body: some View {
        Form {
            TextGeneratorColorControls(title: "Outline Color", channelPrefix: "Outline", color: $state.color, format: format)
        }.formStyle(.columns)
            .onChange(of: format, initial: true) { _, format in state.color.resetInput(for: format) }
    }
}

@main struct StillImageCheck {
	@MainActor static func main() async {
		do {
			try await check()
		} catch {
			print("FAIL \(error.localizedDescription)")
			exit(1)
		}
	}

	@MainActor private static func checkSVGReturn(projectWindow: MetadataWindow, graphic: URL,
		background: MediaAssetRecord, backgroundURL: URL) async throws {
		let image = try await ProjectImportCoordinator.importAsset(at: graphic)
		var project = TrimatoProject(name: "SVG return")
		project.format.width = 64
		project.format.height = 32
		project.format.frameRate = 30
		project.media = [background, image]
		let primary = project.createTrack(kind: .video, name: "Primary Video")
		_ = try project.append(asset: background, segments: nil, toTrack: primary)
		let controller = ProjectController(document: ProjectDocument(project: project))
		let sources = NSHostingController(rootView: SourceMetadataHost(controller: controller))
		projectWindow.contentViewController = sources
		sources.view.layoutSubtreeIfNeeded()
		let player = ProjectPlayerViewModel()
		player.player.isMuted = true
		let urls = [image.id: graphic, background.id: backgroundURL]
		func prepare() async throws {
			player.prepare(project: controller.project, mediaURLs: urls)
			for _ in 0..<800 where player.isPreparing || !player.canControlPlayback {
				try await Task.sleep(for: .milliseconds(10))
			}
			precondition(!player.isPreparing && player.canControlPlayback && player.errorMessage == nil)
		}
		try await prepare()
		let origin = ClipEditorSourceImageReturn(assetID: image.id, navigation: controller.workspaceNavigation)
		let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(image.id),
			segments: image.sourceEdit)
		let root = ClipEditorWindowView(controller: controller, asset: image, editSelection: .asset(image.id),
			initialSegments: image.sourceEdit, commandContext: context)
		let board = ClipEditorWindowController(title: "SVG check", rootView: root, commandContext: context)
		guard let host = board.window else { fatalError("Image window unavailable") }
		for _ in 0..<150 where !context.imageSourceReady {
			host.contentView?.layoutSubtreeIfNeeded()
			try await Task.sleep(for: .milliseconds(20))
		}
		precondition(context.imageSourceReady && context.imageTrackID == primary && !host.isVisible)
		context.setKeyWindow(true)
		ClipEditorCommandRouter.shared.activate(context)
		context.imageTrackID = nil
		context.newImageTrackName = "Graphic"
		ClipEditorCommandRouter.shared.perform(.append)
		precondition(controller.project.tracks.count == project.tracks.count + 1 && host.attachedSheet == nil)
		try await prepare()
		precondition(board.windowShouldClose(host))
		board.close()
		precondition(ClipEditorCommandRouter.shared.activeContext == nil && !context.isKeyWindow)
		precondition(!origin.finishIfReady(in: controller, windowReady: false))
		projectWindow.simulatesKeyWindow = true
		defer { projectWindow.simulatesKeyWindow = false }
		precondition(origin.finishIfReady(in: controller, windowReady: true))
		for _ in 0..<100 where (projectWindow.firstResponder as? NSButton)?.title != image.name {
			try await Task.sleep(for: .milliseconds(10))
		}
		precondition((projectWindow.firstResponder as? NSButton)?.title == image.name)
		let scope = EditorAccessibilityFocusScope()
		scope.boundaryView = sources.view
		player.scopeKeyboardCommands { scope.containsInputFocus }
		func send(_ name: String, _ key: UInt16) -> Bool {
			let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
				timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: projectWindow.windowNumber,
				context: nil, characters: name, charactersIgnoringModifiers: name, isARepeat: false, keyCode: key)!
			return player.handleEditorKeyEvent(event) == nil
		}
		// Simulate observed pane ownership. No live VoiceOver input or focus changes.
		let slider = NativePlayheadSlider.PlayheadSlider()
		slider.frame = NSRect(x: 0, y: 0, width: 150, height: 22)
		projectWindow.contentView = slider
		scope.boundaryView = slider
		precondition(projectWindow.makeFirstResponder(slider))
		for _ in 0..<2 {
			if NSWorkspace.shared.isVoiceOverEnabled { precondition(!send("k", 40)) }
			scope.recordVoiceOverFocus(true)
			precondition(send(" ", 49))
			for _ in 0..<100 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
			precondition(player.isPlaying && send("k", 40))
			for _ in 0..<100 where player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
			precondition(!player.isPlaying)
			scope.recordVoiceOverFocus(false)
		}
		print("PASS: SVG placement, actual rebuild, Cutting Board closure, source return and muted transport with simulated focus")
	}

	@MainActor private static func check() async throws {
        precondition(NSApp == nil)
        setbuf(stdout, nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Graphic.png")
        let rect = CGRect(x: 0, y: 0, width: 64, height: 32)
        let ci = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5)).cropped(to: rect)
        let cg = CIContext().createCGImage(ci, from: rect)!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, cg, nil)
        precondition(CGImageDestinationFinalize(destination))
        let rotatedURL = directory.appendingPathComponent("Rotated.jpg")
        let jpeg = CGImageDestinationCreateWithURL(rotatedURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(jpeg, cg, [kCGImagePropertyOrientation: 6] as CFDictionary)
        precondition(CGImageDestinationFinalize(jpeg))
        let rotated = try StillImageRenderer.decode(rotatedURL)
        precondition(rotated.extent.width == 32 && rotated.extent.height == 64, "EXIF orientation was lost")
        let source = try await ProjectImportCoordinator.importAsset(at: url)
        let relinked = try ProjectController.validatedRelinkReplacement(source, for: source,
            requiredEnd: ProjectTime(seconds: 20))
        precondition(relinked.duration.seconds == 5 && relinked.image == source.image)
        print("PASS: relinking an image used for 20 seconds retains its five-second source duration")
        precondition(source.image != nil && source.duration.seconds == 5 && !source.hasAudio && source.hasVideo)
        precondition(source.mediaKind == .image && source.mediaKind.symbol == "photo")
        precondition(MediaSelection.isSupportedMedia(url))
		let svg = directory.appendingPathComponent("graphic.svg")
		try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="32"><rect width="32" height="32" fill="red"/></svg>"#.utf8).write(to: svg)
		let pdf = directory.appendingPathComponent("graphic.pdf")
		var pageRect = rect
		let pdfContext = CGContext(pdf as CFURL, mediaBox: &pageRect, nil)!
		for color in [NSColor.red, NSColor.blue] {
			pdfContext.beginPDFPage(nil)
			pdfContext.setFillColor(color.cgColor)
			pdfContext.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
			pdfContext.endPDFPage()
		}
		pdfContext.closePDF()
		// Lossless 64 by 32 red rectangle. Image I/O reads WebP but may lack a writer.
		let webp = directory.appendingPathComponent("graphic.webp")
		try Data(base64Encoded: "UklGRiIAAABXRUJQVlA4TBUAAAAvP8AHAAcQ/Y/+B4CE8P+8GtH/1AcA")!.write(to: webp)
		var samples = [svg, pdf, webp]
		let writers = CGImageDestinationCopyTypeIdentifiers() as! [String]
		for ext in ["tiff", "bmp", "gif", "jp2", "heic", "avif", "tga"] {
			guard let type = UTType(filenameExtension: ext), writers.contains(type.identifier) else { continue }
			let sample = directory.appendingPathComponent("graphic." + ext)
			guard let output = CGImageDestinationCreateWithURL(sample as CFURL, type.identifier as CFString, 1, nil) else { continue }
			CGImageDestinationAddImage(output, cg, nil)
			precondition(CGImageDestinationFinalize(output))
			samples.append(sample)
		}
		for sample in samples {
			print("Checking", sample.lastPathComponent)
			precondition(MediaSelection.isSupportedMedia(sample) && MediaSelection.isImage(sample))
			let record = try await ProjectImportCoordinator.importAsset(at: sample)
			precondition(record.image != nil && record.naturalWidth == 64 && record.naturalHeight == 32)
			let still = try StillImageRenderer.decode(sample)
			var bytes = [UInt8](repeating: 0, count: 64 * 32 * 4)
			CIContext().render(still, toBitmap: &bytes, rowBytes: 256, bounds: rect, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
			precondition(bytes[0] > 50 && bytes[2] < 40 && bytes[3] > 50, "Missing red pixel in \(sample.lastPathComponent)")
			if sample == svg || sample == pdf { precondition(bytes[255] == 0) }
			let thumbnail = try await StillImageRenderer.preview(source: sample, settings: ImageAppearance(), size: rect.size)
			precondition(thumbnail.width == 64 && thumbnail.height == 32)
		}
		print("PASS: imports, pixel colors and vector transparency", samples.map(\.pathExtension))
        var settings = ImageAppearance()
        settings.rotation = 90; settings.flippedHorizontally = true; settings.scale = 75
        settings.imageTransparent = false
        settings.imageBackground = ImageBackgroundColor(red: 0, green: 0, blue: 1)
        let preview = try await StillImageRenderer.preview(source: url, settings: settings, size: CGSize(width: 64, height: 64))
        precondition(preview.width == 64 && preview.height == 64)
        for duration in [0, Double.nan, 86401] {
            do { try StillImageRenderer.validate(seconds: duration, settings: settings); fatalError("Invalid duration accepted") } catch { }
        }
        var project = TrimatoProject(name: "Image check")
        project.format.width = 64; project.format.height = 64; project.format.frameRate = 30
        project.media = [source]
        let track = project.createTrack(kind: .video, name: "Images")
        let clip = try project.append(asset: source, segments: nil, toTrack: track)
        try project.updateImage(editing: .timelineClip(clip), settings: settings, seconds: 0.5)
        precondition(project.asset(id: source.id)?.duration.seconds == 5)
        var defaults = ImageAppearance(); defaults.scale = 50
        precondition(project.timelineClip(id: clip)?.imageAppearance == settings)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let undo = UndoManager(); undo.groupsByEvent = false; controller.installUndoManager(undo)
        undo.beginUndoGrouping()
        try controller.updateImage(editing: .timelineClip(clip), settings: defaults, seconds: 1)
        undo.endUndoGrouping()
        precondition(controller.project.timelineClip(id: clip)?.duration.seconds == 1)
        undo.undo()
        precondition(controller.project.timelineClip(id: clip)?.imageAppearance == settings)
        precondition(controller.project.timelineClip(id: clip)?.duration.seconds == 0.5)
        let placementController = ProjectController(document: ProjectDocument(project: project))
        let sourceContext = ClipPlacementCommandContext(controller: placementController, editSelection: .asset(source.id), segments: source.sourceEdit)
        sourceContext.imageDraft = defaults
        sourceContext.imageSeconds = 2
        precondition(!sourceContext.hasUncommittedChanges && !sourceContext.hasPendingQuitChanges)
        precondition(!sourceContext.performUpdate(), "Source image must not offer an update operation")
        let first = try placementController.placeImage(editing: .asset(source.id), settings: defaults, seconds: 2, placement: .append, trackID: track)
        let second = try placementController.placeImage(editing: .asset(source.id), settings: settings, seconds: 3, placement: .append, trackID: track)
        precondition(placementController.project.timelineClip(id: first)?.imageAppearance == defaults)
        precondition(placementController.project.timelineClip(id: first)?.duration.seconds == 2)
        precondition(placementController.project.timelineClip(id: second)?.imageAppearance == settings)
        precondition(placementController.project.timelineClip(id: second)?.duration.seconds == 3)
        precondition(placementController.project.asset(id: source.id) == source)
        precondition(!sourceContext.hasUncommittedChanges && !sourceContext.hasPendingQuitChanges)
        let timelineContext = ClipPlacementCommandContext(controller: placementController, editSelection: .timelineClip(first), segments: placementController.project.timelineClip(id: first)!.segments)
        timelineContext.imageSeconds = 1
        precondition(timelineContext.hasUncommittedChanges && timelineContext.hasPendingQuitChanges)
        precondition(timelineContext.performUpdate())
        precondition(!timelineContext.hasUncommittedChanges)
        precondition(placementController.project.timelineClip(id: first)?.duration.seconds == 1)
        precondition(placementController.project.timelineClip(id: second)?.duration.seconds == 3)
        precondition(placementController.project.asset(id: source.id) == source)
        print("PASS: source edits do not require save on close or quit; placements retain independent settings; timeline updates remain explicit")
        let data = try JSONEncoder().encode(project)
        let reopened = try JSONDecoder().decode(TrimatoProject.self, from: data)
        precondition(reopened.timelineClip(id: clip)?.imageAppearance == settings)
        precondition(reopened.asset(id: source.id)?.image == source.image)
        print("PASS: image import, format selection, metadata, appearance, duration validation, independent instances, and project round trip")
        if !CommandLine.arguments.contains("--controls-only") {
		let sequence = try ImageSequenceImporter.sequence(at: [svg, pdf, webp])
		let movie = directory.appendingPathComponent("Sequence.mov")
		let sequenceRecord = try await ImageSequenceImporter.render(sequence, frameRate: 12, loopCount: 2,
			preserveTransparency: true, to: movie)
		precondition(sequenceRecord.duration == ProjectTime(seconds: 0.5))
		print("PASS: mixed-format image sequence with two loops")
		for sample in [svg, pdf, webp] {
			let result = try await ProjectCompositionBuilder.build(project: reopened, mediaURLs: [source.id: sample])
			defer { result.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) } }
			let generator = AVAssetImageGenerator(asset: result.composition)
			generator.videoComposition = result.videoComposition
			let frame = try await generator.image(at: .zero).image
			precondition(frame.width == 64 && frame.height == 64)
			print("PASS: composed", sample.pathExtension)
		}
		let urls = [source.id: url]
        for blend in ImageAppearance.Blend.allCases {
            var draft = reopened
            settings.blend = blend
            try draft.updateImage(editing: .timelineClip(clip), settings: settings, seconds: 0.5)
            let result = try await ProjectCompositionBuilder.build(project: draft, mediaURLs: urls)
            defer { result.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) } }
            let duration = try await result.composition.load(.duration)
            precondition(abs(duration.seconds - 0.5) < 0.04)
            let generator = AVAssetImageGenerator(asset: result.composition)
            generator.videoComposition = result.videoComposition
            let frame = try await generator.image(at: .zero).image
            precondition(frame.width == 64 && frame.height == 64)
            print("PASS: actual project frame with \(blend.rawValue) blend")
        }
        // Compare blend output against a known blue layer, not just a nonempty frame.
        var blue = GeneratorDefinition(); blue.kind = .solidColor; blue.color = .blue
        blue.width = 64; blue.height = 64; blue.duration = ProjectTime(seconds: 1)
        let blueSource = blue.assetRecord()
        var blended = reopened
        blended.media.append(blueSource)
        let blueClip = TimelineClip(assetID: blueSource.id, name: "Blue", segments: blueSource.sourceEdit)
        blended.tracks.insert(TimelineTrack(name: "Background", kind: .video, role: .primaryVideo, clips: [blueClip]), at: 0)
        var colors: [ImageAppearance.Blend: [UInt8]] = [:]
        var afterBlend: [ImageAppearance.Blend: [UInt8]] = [:]
        for blend in [ImageAppearance.Blend.normal, .multiply, .screen] {
            var appearance = ImageAppearance(); appearance.blend = blend
            try blended.updateImage(editing: .timelineClip(clip), settings: appearance, seconds: 0.5)
            let result = try await ProjectCompositionBuilder.build(project: blended, mediaURLs: urls)
            let generator = AVAssetImageGenerator(asset: result.composition); generator.videoComposition = result.videoComposition
            let frame = try await generator.image(at: .zero).image
            var bytes = [UInt8](repeating: 0, count: 4)
            CIContext().render(CIImage(cgImage: frame), toBitmap: &bytes, rowBytes: 4,
                bounds: CGRect(x: 32, y: 32, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            colors[blend] = bytes
            let after = try await generator.image(at: CMTime(seconds: 0.75, preferredTimescale: 600)).image
            CIContext().render(CIImage(cgImage: after), toBitmap: &bytes, rowBytes: 4,
                bounds: CGRect(x: 32, y: 32, width: 1, height: 1), format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            afterBlend[blend] = bytes
            bytes = colors[blend]!

            if blend == .normal, let composition = result.videoComposition {
                let expected = bytes
                composition.customVideoCompositorClass = ImageBlendCompositor.self
                let check = AVAssetImageGenerator(asset: result.composition); check.videoComposition = composition
                let custom = try await check.image(at: .zero).image
                CIContext().render(CIImage(cgImage: custom), toBitmap: &bytes, rowBytes: 4,
                    bounds: CGRect(x: 32, y: 32, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                print("Native/custom normal samples: \(expected) / \(bytes)")
                precondition(zip(expected, bytes).allSatisfy { abs(Int($0) - Int($1)) < 15 }, "Normal color changes when blend processing is enabled")
            }
            result.temporaryMediaURLs.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        print("Blend sample values: \(colors); after the image ends: \(afterBlend)")
        for blend in [ImageAppearance.Blend.multiply, .screen] {
            precondition(zip(afterBlend[.normal]!, afterBlend[blend]!).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
                "The opaque background changed color after the blend ended")
        }
        precondition(Int(colors[.normal]![0]) > Int(colors[.multiply]![0]) + 30)
        precondition(Int(colors[.screen]![2]) > Int(colors[.normal]![2]) + 30)
        print("PASS: actual transparent image blends differ correctly over a video layer")
        let output = directory.appendingPathComponent("image.mp4")
        try await ProjectExporter.export(project: reopened, mediaURLs: urls,
            format: .h264MP4, to: output, progress: { _ in })
        let exported = AVURLAsset(url: output)
        let videos = try await exported.loadTracks(withMediaType: .video)
        let audios = try await exported.loadTracks(withMediaType: .audio)
        precondition(videos.count == 1 && audios.isEmpty)
        print("PASS: still-image project export contains video and no fabricated audio; no app activation or playback")
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = MetadataWindow(contentRect: NSRect(x: -20000, y: -20000, width: 500, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.ignoresMouseEvents = true
        window.contentViewController = NSHostingController(rootView: SourceMetadataHost(controller: controller))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        func outline(in view: NSView) -> NSOutlineView? {
            if let found = view as? NSOutlineView { return found }
            return view.subviews.lazy.compactMap { outline(in: $0) }.first
        }
        var foundImage = false
        for _ in 0..<100 {
            if let outline = outline(in: window.contentView!) {
                outline.expandItem(nil, expandChildren: true)
                for row in 0..<outline.numberOfRows {
                    if let button = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSButton,
                       button.title == source.name {
                        print("Source AX: image=\(button.image != nil) viewRole=\(String(describing: button.accessibilityRole())) viewValue=\(String(describing: button.accessibilityValue())) cellRole=\(String(describing: button.cell?.accessibilityRole())) cellValue=\(String(describing: button.cell?.accessibilityValue()))")
                        precondition(button.image != nil && button.cell?.accessibilityRole() == .button)
                        precondition(button.accessibilityValue() as? String == "Image" && button.cell?.accessibilityValue() as? String == "Image")
						precondition(button.acceptsFirstResponder)
						foundImage = true
                    }
                }
            }
            if foundImage { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(foundImage, "Image source was not available in the native outline")
		window.simulatesKeyWindow = true
		let origin = ClipEditorSourceImageReturn(assetID: source.id, navigation: controller.workspaceNavigation)
		precondition(origin.finishIfReady(in: controller, windowReady: true))
		for _ in 0..<50 where !(window.firstResponder is NSButton) {
			try await Task.sleep(for: .milliseconds(10))
		}
		precondition((window.firstResponder as? NSButton)?.title == source.name)
		window.simulatesKeyWindow = false
		try await checkSVGReturn(projectWindow: window, graphic: svg, background: source, backgroundURL: url)
        var placementFeedback: [String] = []
        sourceContext.placementFeedback = { placementFeedback.append($0) }
        let preferenceDomain = "Trimato.ColorEntryCheck.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: preferenceDomain)!
        defer { preferences.removePersistentDomain(forName: preferenceDomain) }
		preferences.set(InterfaceTextSize.standard.rawValue, forKey: AppPreferenceKey.interfaceTextSize)
        let boardController = NSHostingController(rootView: ImageCuttingBoard(context: sourceContext)
			.frame(minWidth: 740)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(preferences))
		boardController.sizingOptions = .minSize
        let board = boardController.view
		window.contentViewController = boardController
		window.setContentSize(NSSize(width: 900, height: 760))
        board.layoutSubtreeIfNeeded()
        func containsScrollView(_ view: NSView) -> Bool {
            view is NSScrollView || view.subviews.contains(where: containsScrollView)
        }
		let initialScroll = containsScrollView(board)
		sourceContext.hostWindow = window
		window.simulatesKeyWindow = true
		sourceContext.setKeyWindow(true)
		func trackEnabled(in view: NSView) -> Bool {
			guard let picker = accessibilityElements(in: view).first(where: {
				read($0, "accessibilityIdentifier") as? String == "trimato.cutting-board.image-track"
			}), let enabled = read(picker, "isAccessibilityEnabled") as? Bool else {
				fatalError("Video Track picker state unavailable")
			}
			return enabled
		}
		precondition(!sourceContext.imageSourceReady && trackEnabled(in: board))
        for _ in 0..<100 {
            if sourceContext.imageSourceReady { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(sourceContext.imageSourceReady)
        board.layoutSubtreeIfNeeded()
        func accessibilityElements(in root: NSView = board) -> [NSObject] {
            var visited = Set<ObjectIdentifier>(), result: [NSObject] = []
            func walk(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                if object.responds(to: NSSelectorFromString("accessibilityRole")) { result.append(object) }
                if object.responds(to: NSSelectorFromString("accessibilityChildren")),
                   let children = object.value(forKey: "accessibilityChildren") as? [NSObject] { children.forEach(walk) }
            }
            walk(root)
            return result
        }
        func read(_ element: NSObject, _ key: String) -> Any? {
            element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
        }
		let elements = accessibilityElements()
		precondition(trackEnabled(in: board))
		print("PASS: Video Track remains available throughout preparation")
		let scrollCount = elements.filter { read($0, "accessibilityRole") as? String == "AXScrollArea" }.count
		let readyScroll = containsScrollView(board)
		let separateSteppers = elements.filter {
			read($0, "accessibilityRole") as? String == "AXIncrementor" &&
				read($0, "isAccessibilityElement") as? Bool == true
		}
		var failures: [String] = []
		if initialScroll || readyScroll || scrollCount > 0 {
			failures.append("Scroll area at opening: \(initialScroll), when ready: \(readyScroll), accessible scroll areas: \(scrollCount)")
		}
		if !separateSteppers.isEmpty {
			failures.append("Separate accessible steppers: \(separateSteppers.count)")
		}
		if window.contentMinSize.height < board.fittingSize.height {
			failures.append("Test window minimum height \(window.contentMinSize.height) is below fitting height \(board.fittingSize.height)")
		}
		if !failures.isEmpty {
			throw NSError(domain: "StillImageCheck", code: 1, userInfo: [
				NSLocalizedDescriptionKey: "Image Cutting Board. " + failures.joined(separator: ". ")
			])
		}
		let imagePreviews = elements.filter { read($0, "accessibilityIdentifier") as? String == "trimato.cutting-board.image-preview" }
		precondition(imagePreviews.count == 1 && read(imagePreviews[0], "accessibilityRole") as? String == "AXImage")
		precondition(read(imagePreviews[0], "accessibilityLabel") as? String == source.name)
		precondition(elements.prefix { $0 !== imagePreviews[0] }.allSatisfy {
			!["AXSlider", "AXPopUpButton", "AXButton"].contains(read($0, "accessibilityRole") as? String ?? "")
		})
		print("PASS: one named source image before the adjustment and placement controls")
		func verifyImageEntry(in host: NSView) async throws {
			for _ in 0..<100 {
				host.layoutSubtreeIfNeeded()
				let images = accessibilityElements(in: host).filter {
					read($0, "accessibilityIdentifier") as? String == "trimato.cutting-board.image-preview"
				}
				if window.firstResponder === host,
					images.count == 1,
					let focused = read(host, "accessibilityFocusedUIElement") as? NSObject,
					focused === images[0],
					read(focused, "accessibilityIdentifier") as? String == "trimato.cutting-board.image-preview",
					read(focused, "accessibilityRole") as? String == "AXImage",
					read(focused, "isAccessibilityFocused") as? Bool == true {
					print("PASS: native responder and named image focus in the inactive test window")
					return
				}
				try await Task.sleep(for: .milliseconds(10))
			}
			let current = read(host, "accessibilityFocusedUIElement") as? NSObject
			print("Focus diagnostic", window.firstResponder as Any, current as Any,
				current.flatMap { read($0, "accessibilityIdentifier") } as Any,
				current.flatMap { read($0, "isAccessibilityFocused") } as Any,
				window.attachedSheet as Any, window.isKeyWindow)
			preconditionFailure("Image did not receive initial focus")
		}
		try await verifyImageEntry(in: board)
		let fields = elements.filter { read($0, "accessibilityRole") as? String == "AXSlider" }
		precondition(fields.count == 6, "Expected six accessible sliders, found \(fields.count)")
        func nativeFields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? view.subviews.flatMap(nativeFields)
        }
		func sliders(_ view: NSView) -> [NumericValueSlider] {
			if let slider = view as? NumericValueSlider { return [slider] }
			return view.subviews.flatMap(sliders)
		}
		let native = sliders(board)
		precondition(nativeFields(board).isEmpty)
        precondition(native.count == 6)
        let expectedLabels = ["Duration in Seconds", "Scale", "Horizontal Offset", "Vertical Offset", "Rotation", "Opacity"]
		func fieldLabel(_ field: NSObject, in elements: [NSObject]) -> String? {
			let title = read(field, "accessibilityTitleUIElement") as? NSObject
			let label = title ?? elements.first { item in
				let targets = read(item, "accessibilityServesAsTitleForUIElements") as? [NSObject]
				return targets?.contains { $0 === field } == true
			}
			let linked = label.flatMap { read($0, "accessibilityValue") }
			return [linked, read(field, "accessibilityTitle"), read(field, "accessibilityLabel")]
				.compactMap { ($0 as? NSAttributedString)?.string ?? $0 as? String }
				.first { !$0.isEmpty }
		}
		let fieldLabels = fields.compactMap { fieldLabel($0, in: elements) }
		precondition(fieldLabels == expectedLabels, "Unexpected numeric labels: \(fieldLabels)")
		func verifyFieldOrder(_ inputs: [NSView], in view: NSView, window: NSWindow) {
			let frames = inputs.map { $0.convert($0.bounds, to: view) }
			for frame in frames {
				precondition(view.bounds.contains(frame), "Field \(frame) outside window \(view.bounds)")
			}
			for (previous, next) in zip(frames, frames.dropFirst()) {
				precondition(previous.maxY <= next.minY || (previous.midY == next.midY && previous.maxX <= next.minX),
					"Numeric fields do not follow reading order")
			}
			window.recalculateKeyViewLoop()
			var keyView: NSView? = inputs.first
			var visitedKeys = Set<ObjectIdentifier>(), keyboardFields: [ObjectIdentifier] = []
			while let current = keyView, visitedKeys.insert(ObjectIdentifier(current)).inserted {
				if inputs.contains(where: { $0 === current }) { keyboardFields.append(ObjectIdentifier(current)) }
				keyView = current.nextValidKeyView
			}
			precondition(keyboardFields == inputs.map(ObjectIdentifier.init), "Keyboard field order differs from visual order")
		}
		verifyFieldOrder(native, in: board, window: window)
		let scale = native[1]
		precondition(window.makeFirstResponder(scale) && window.firstResponder === scale)
		let savedDraft = sourceContext.imageDraft
		sourceContext.imageDraft?.opacity = 72
		try await pause()
		sourceContext.setKeyWindow(false)
		try await pause()
		sourceContext.setKeyWindow(true)
		try await pause()
		precondition(window.firstResponder === scale, "Image refresh or reactivation reclaimed focus")
		sourceContext.imageDraft = savedDraft
		window.simulatesKeyWindow = false
		sourceContext.setKeyWindow(false)
        print("PASS: all six visible labels and the native keyboard field order match the linear layout")

		func press(_ keyCode: UInt16, _ char:String, shift: Bool = false, repeating: Bool = false) async throws {
			let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: char, charactersIgnoringModifiers: char, isARepeat: repeating, keyCode: keyCode)!
			window.sendEvent(event)
			try await Task.sleep(for:.milliseconds(15))
		}
		func pause() async throws { try await Task.sleep(for: .milliseconds(45)) }
		func verify(_ editing: Int? = nil) {
			let tree = accessibilityElements()
			let controls = tree.filter { ["AXSlider", "AXTextField"].contains(read($0,"accessibilityRole") as? String ?? "") }
			precondition(controls.count == 6, "Extra focusable value")
			for (index, control) in controls.enumerated() {
				let slider = native[index]
				precondition(fieldLabel(control, in: tree) == slider.setting.rawValue)
				precondition(read(control, "accessibilityRole") as? String == (index == editing ? "AXTextField" : "AXSlider"))
				if index != editing {
					precondition(read(control, "accessibilityValueDescription") as? String == slider.displayValue)
					precondition((read(control,"accessibilityCustomActions") as? [NSAccessibilityCustomAction])?.map(\.name) == ["Enter Value"])
				}
			}
		}
		let up = "\u{F700}", down = "\u{F701}", left = "\u{F702}", right = "\u{F703}"
		verify()
		for (i,slider) in native.enumerated() {
			let setting = slider.setting
			guard let cell = slider.cell as? NumericValueCell else { fatalError() }
			print("Check",setting.rawValue,slider.convert(slider.bounds,to:board))
			precondition(window.makeFirstResponder(slider) && window.firstResponder === slider)
			let initial = slider.doubleValue
			let unit = i == 0 ? 0.1 : 1.0
			for count in 1...5 {
				try await press(125,down,repeating:count > 1)
				precondition(abs(slider.doubleValue - (initial - Double(count)*unit)) < 1e-8,"Down \(slider.doubleValue)")
			}
			for count in 1...5 {
				try await press(126,up,repeating:count > 1)
				precondition(abs(slider.doubleValue - (initial - Double(5-count)*unit)) < 1e-8)
			}
			for (a,b,c,d) in [(UInt16(123),left,UInt16(124),right),(125,down,126,up)] {
				try await press(a,b,shift:true)
				precondition(abs(slider.doubleValue - (initial - 10*unit)) < 1e-8)
				try await press(c,d,shift:true)
				precondition(slider.doubleValue == initial)
			}
			for _ in 0..<8 {
				precondition(cell.accessibilityPerformDecrement() && abs(slider.doubleValue - (initial-unit)) < 1e-8)
				precondition(cell.accessibilityPerformIncrement() && slider.doubleValue == initial)
			}
			verify()
			try await press(36,"\r")
			try await pause()
			verify(i)
			guard let editor = window.firstResponder as? NSTextView else { fatalError("No editor") }
			precondition(editor.selectedRange() == NSRange(location:0,length:(editor.string as NSString).length),"Missing selection \(editor.selectedRange())")
			let number = (2...4).contains(i) ? "-15.375" : "25.375"
			for c in number {
				editor.insertText(String(c),replacementRange:editor.selectedRange())
				try await Task.sleep(for:.milliseconds(15))
			}
			precondition(editor.string == number && slider.doubleValue == initial)
			try await press(36,"\r")
			try await pause()
			print("Committed",slider.doubleValue,slider.displayValue)
			precondition(slider.doubleValue == Double(number) && window.firstResponder === slider)
			verify()
			let enter = cell.accessibilityCustomActions()!.first!
			precondition(enter.handler?() == true)
			try await pause()
			verify(i)
			let edit = window.firstResponder as! NSTextView
			edit.insertText("73",replacementRange:edit.selectedRange())
			try await press(53,"\u{1b}")
			try await pause()
			precondition(window.firstResponder === slider && slider.doubleValue == Double(number),"Cancel failed")
			verify()
			try await press(36,"\r")
			let invalid = window.firstResponder as! NSTextView
			invalid.insertText("9999999",replacementRange:invalid.selectedRange())
			try await press(36,"\r")
			verify(i)
			precondition(window.firstResponder === invalid)
			precondition(board.bounds.height <= 760, "Validation expanded window to \(board.bounds)")
			invalid.selectAll(nil)
			invalid.insertText("12.625" + setting.unit,replacementRange:invalid.selectedRange())
			try await press(36,"\r")
			precondition(slider.doubleValue == 12.625)
			verify()
			let slot = slider.superview as! NSStackView
			let readout = slot.views.compactMap { $0 as? NumericReadout }.first!
			precondition(!readout.isAccessibilityElement())
			precondition(slot.views.compactMap { $0 as? NSImageView }.first?.image != nil)
			let point = readout.convert(CGPoint(x: 6, y: 6), to: nil)
			let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
				windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
			window.sendEvent(event)
			try await pause()
			verify(i)
			let input = nativeFields(board).first!
			try await type(["2.75", "125.5", "-12.25", "18.75", "45.25", "25"][i], in: input, window: window)
			try await press(48, "\t")
			try await pause()
			verify()
		}
		precondition(sourceContext.imageSeconds == 2.75 && sourceContext.imageDraft?.opacity == 25)
		print("PASS: repeated arrows, Shift, accessibility actions, Return, Escape, range validation, mouse and Tab")
        precondition(!accessibilityElements().contains { read($0, "accessibilityRole") as? String == "AXColorWell" })
        func visibleText() -> [String] {
            accessibilityElements().map { read($0, "accessibilityValue") }.compactMap {
                ($0 as? NSAttributedString)?.string ?? $0 as? String
            }
        }
        precondition(!visibleText().contains("Background Color"))
        sourceContext.imageDraft?.imageTransparent = false
        sourceContext.imageDraft?.imageBackground = .black
        try await Task.sleep(for: .milliseconds(100))
        precondition(visibleText().contains("Background Color"))
		precondition(nativeFields(board).isEmpty, "Named color should require no extra text field")
        let namedMenus = accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXPopUpButton" }
        print("Named color menu values:", namedMenus.map { String(describing: read($0, "accessibilityValue")) })
        precondition(namedMenus.contains {
            let value = read($0, "accessibilityValue")
            return ((value as? NSAttributedString)?.string ?? value as? String) == "Black"
        }, "Background color must expose its selected name")
        sourceContext.imageDraft?.imageBackground = ImageBackgroundColor(red: 18.0 / 255, green: 52.0 / 255, blue: 86.0 / 255)
        try await Task.sleep(for: .milliseconds(100))
        let rgbFields = nativeFields(board)
		precondition(rgbFields.count == 3)
		precondition(Array(rgbFields).map(\.stringValue) == ["18", "52", "86"])
        precondition(visibleText().filter { ["Red", "Green", "Blue", "Opacity"].contains($0) } == ["Red", "Green", "Blue", "Opacity"])
		try await type("256", in: rgbFields[0], window: window)
        let beforeInvalidColor = placementController.project
        precondition(sourceContext.place(.append, onTrack: track) == nil)
        precondition(placementController.project == beforeInvalidColor && placementFeedback.isEmpty)
        precondition(sourceContext.presentedError?.message.contains("0 to 255") == true)
        sourceContext.presentedError = nil
		for (field, value) in zip(rgbFields, ["125", "0", "255"]) {
            try await type(value, in: field, window: window)
        }
        guard let append = accessibilityElements().first(where: {
            read($0, "accessibilityRole") as? String == "AXButton" && read($0, "accessibilityLabel") as? String == "Append"
        }) else { fatalError("Append button unavailable") }
        let press = NSSelectorFromString("accessibilityPerformPress")
        precondition(append.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        precondition(unsafeBitCast(append.method(for: press), to: Press.self)(append, press))
        try await Task.sleep(for: .milliseconds(25))
        guard case .timelineClip(let appendedID) = placementController.selection else { fatalError("Append did not select a clip") }
        precondition(placementController.project.timelineClip(id: appendedID)?.imageAppearance?.opacity == 25,
                     "Append lost the pending opacity edit")
        let appendedAppearance = placementController.project.timelineClip(id: appendedID)?.imageAppearance
        precondition(appendedAppearance?.imageTransparent == false)
        precondition(appendedAppearance?.imageBackground == ImageBackgroundColor(red: 125.0 / 255, green: 0, blue: 1),
                     "Append lost the pending RGB background color")
        precondition(placementFeedback == ["Clip appended"], "Append must confirm exactly once")
        print("PASS: Image Cutting Board restores RGB values, rejects 256, and appends a color typed one digit at a time")
		print("PASS: Image Cutting Board contains native sliders and no scroll area")
        guard let reset = accessibilityElements().first(where: {
            read($0, "accessibilityRole") as? String == "AXButton" && read($0, "accessibilityLabel") as? String == "Reset Values"
        }) else { fatalError("Reset Values button unavailable") }
        let priorDuration = sourceContext.imageSeconds
        precondition(unsafeBitCast(reset.method(for: press), to: Press.self)(reset, press))
        try await Task.sleep(for: .milliseconds(25))
        precondition(sourceContext.imageDraft == ImageAppearance() && sourceContext.imageSeconds == priorDuration)
        print("PASS: resetting image settings preserves duration")

		for size in InterfaceTextSize.allCases {
			preferences.set(size.rawValue, forKey: AppPreferenceKey.interfaceTextSize)
			let selection = EditorSelection.timelineClip(first)
			let layout = ClipPlacementCommandContext(controller: placementController, editSelection: selection, segments: source.sourceEdit)
			layout.imageDraft?.imageTransparent = false
			layout.imageDraft?.imageBackground = ImageBackgroundColor(red: 0.12, green: 0.34, blue: 0.56)
			let root = ClipEditorWindowView(controller: placementController, asset: source, editSelection: selection,
				initialSegments: source.sourceEdit, commandContext: layout)
				.editorAppearance().environment(\.accessibilityEnabled, true).defaultAppStorage(preferences)
			let owner = ClipEditorWindowController(title: "Image layout", rootView: root, commandContext: layout)
			defer { owner.close() }
			guard let host = owner.window, let view = host.contentView else { fatalError("Missing Cutting Board") }
			for _ in 0..<100 {
				view.layoutSubtreeIfNeeded()
				if layout.imageSourceReady { break }
				try await Task.sleep(for: .milliseconds(20))
			}
			precondition(layout.imageSourceReady && !host.isVisible)
			for format in ColorEntryFormat.allCases {
				preferences.set(format.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
				try await Task.sleep(for: .milliseconds(100))
				host.setContentSize(host.contentMinSize)
				view.layoutSubtreeIfNeeded()
				let controls = accessibilityElements(in: view)
				let inputs = controls.filter { ["AXSlider","AXTextField"].contains(read($0, "accessibilityRole") as? String ?? "") }
				let labels = inputs.compactMap { fieldLabel($0, in: controls) }
				let colors = format.fields.map { $0 == .hexadecimal ? "Background Color Hexadecimal" : $0.rawValue }
				let expected = Array(expectedLabels.prefix(5)) + colors + ["Opacity"]
				print("Image layout", size.title, format.rawValue, host.contentMinSize)
				precondition(labels == expected, "Unexpected field order or missing label: \(labels)")
				precondition(!containsScrollView(view) && nativeFields(view).count == colors.count)
				precondition(!controls.contains { ["AXScrollArea", "AXIncrementor"].contains(read($0, "accessibilityRole") as? String ?? "") })
				verifyFieldOrder(sliders(view), in: view, window: host)
				let originalDestination = layout.imageTrackID
				layout.imageTrackID = nil
				try await pause()
				host.setContentSize(host.contentMinSize)
				view.layoutSubtreeIfNeeded()
				let newControls = accessibilityElements(in: view)
				let fields = newControls.filter { read($0, "accessibilityRole") as? String == "AXTextField" }
				precondition(fields.compactMap { fieldLabel($0, in: newControls) } == colors + ["New Track Name"])
				precondition(!containsScrollView(view) && host.attachedSheet == nil)
				guard let nameInput = nativeFields(view).last else { fatalError("Missing track name") }
				precondition(view.bounds.contains(nameInput.convert(nameInput.bounds, to: view)))
				layout.imageTrackID = originalDestination
			}
		}
		preferences.set(InterfaceTextSize.standard.rawValue, forKey: AppPreferenceKey.interfaceTextSize)
		preferences.set(ColorEntryFormat.rgb.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        let router = ClipEditorCommandRouter.shared
        sourceContext.hostWindow = window
        sourceContext.setKeyWindow(true)
        router.activate(sourceContext)
        defer {
            sourceContext.setKeyWindow(false)
            router.deactivate(sourceContext)
        }

        let destinationTrackID = try placementController.createTrackAndPlaceThrowing(
            .append, editing: .asset(source.id), segments: source.sourceEdit,
            trackKind: .video, trackName: "Shortcut destination", audioSettings: nil,
            announcesConfirmation: false).trackID
        placementController.activeTimelineTrackID = track
        sourceContext.imageTrackID = destinationTrackID
        func type(_ text: String, in field: NSTextField, window: NSWindow) async throws {
			if field.currentEditor() == nil { precondition(window.makeFirstResponder(field)) }
            guard let editor = field.currentEditor() as? NSTextView else { fatalError("Image field editor unavailable") }
            editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            if text.isEmpty { editor.deleteBackward(nil) }
            for character in text {
                editor.insertText(String(character), replacementRange: editor.selectedRange())
                try await Task.sleep(for: .milliseconds(25))
            }
            precondition(editor.string == text)
        }
		precondition(sliders(board)[0].enter?() == true)
        try await type("3.25", in: nativeFields(board)[0], window: window)
        router.perform(.append)
        try await Task.sleep(for: .milliseconds(30))
        guard case .timelineClip(let shortcutClip) = placementController.selection else { fatalError("Append command did not select a clip") }
        precondition(placementController.project.track(id: destinationTrackID)?.clips.contains { $0.id == shortcutClip && $0.duration.seconds == 3.25 } == true)
        precondition(placementFeedback == ["Clip appended", "Clip appended"])
        print("PASS: shared Append command commits pending text, uses the picked track and confirms exactly once")

		let trackCount = placementController.project.tracks.count
		precondition(!accessibilityElements().contains { read($0, "accessibilityLabel") as? String == "Add to Track…" })
		for command in [ClipEditorPlacementCommand.appendToTrack, .insertToTrack, .overwriteOnTrack] {
			router.perform(command)
			try await pause()
			precondition(window.attachedSheet == nil && sourceContext.trackPlacementAction != nil)
			activate(try requireButton("Cancel", in: board), name: "Cancel")
			try await pause()
			precondition(sourceContext.trackPlacementAction == nil && placementController.project.tracks.count == trackCount)
		}
		func requireButton(_ name: String, in view: NSView) throws -> NSObject {
			guard let item = button(name, in: view) else { fatalError("Missing \(name)") }
			return item
		}
		sourceContext.imageTrackID = nil
		try await pause()
		precondition(visibleText().contains("Create New Track"))
		guard let name = nativeFields(board).first else { fatalError("Missing track name") }
		precondition(nativeFields(board).count == 1 && visibleText().contains("New Track Name"))
		try await type("   ", in: name, window: window)
		precondition(!router.isAvailable(.append))
		router.perform(.append)
		precondition(placementController.project.tracks.count == trackCount && placementFeedback.count == 2)
		try await type("Image layer", in: name, window: window)
		precondition(router.isAvailable(.append) && placementController.project.tracks.count == trackCount)
		sourceContext.imageDraft?.opacity = 55
		activate(try requireButton("Append", in: board), name: "Append")
		for _ in 0..<100 where placementFeedback.count < 3 {
			try await Task.sleep(for: .milliseconds(10))
		}
		guard case .timelineClip(let newClipID) = placementController.selection,
			let newTrackID = sourceContext.imageTrackID else { fatalError("Image track placement failed") }
		precondition(placementController.project.track(id: newTrackID)?.name == "Image layer")
		precondition(placementController.project.track(id: newTrackID)?.clips.contains {
			$0.id == newClipID && $0.duration.seconds == 3.25 && $0.imageAppearance?.opacity == 55
		} == true)
		try await pause()
		precondition(nativeFields(board).isEmpty && visibleText().contains("Image layer"))
		precondition(window.attachedSheet == nil && !sourceContext.hasUncommittedChanges)
		precondition(placementFeedback == ["Clip appended", "Clip appended", "Clip appended"])
		precondition(placementController.project.asset(id: source.id) == source)
		print("PASS: inline destination, shortcut cancellation, validation, creation and confirmation without a sheet")

        let closingContext = ClipPlacementCommandContext(controller: placementController,
            editSelection: .timelineClip(newClipID), segments: placementController.project.timelineClip(id: newClipID)!.segments)
        let closingHost = NSHostingController(rootView: ImageCuttingBoard(context: closingContext)
            .environment(\.accessibilityEnabled, true))
        // Register the normal close and quit handlers, but mount the view in the invisible test window.
        let closingController = ClipEditorWindowController(title: "Image close check", rootView: EmptyView(), commandContext: closingContext)
        window.contentViewController = closingHost
		for _ in 0..<500 {
			if sliders(closingHost.view).first?.isEnabled == true && closingContext.effectsReady { break }
			try await Task.sleep(for: .milliseconds(10))
		}
		precondition(sliders(closingHost.view).first?.enter?() == true)
        guard let closingDuration = nativeFields(closingHost.view).first else { fatalError("Timeline image duration field unavailable") }
        try await type("4.5", in: closingDuration, window: window)
        precondition(closingContext.hasUncommittedChanges && closingContext.hasPendingQuitChanges)
        precondition(!closingController.windowShouldClose(window) && closingContext.closeConfirmationRequested)
        precondition(placementController.project.timelineClip(id: newClipID)?.duration.seconds == 3.25)
		closingContext.chooseCloseDecision(.cancel)
		closingContext.completeCloseConfirmation()
		precondition(!closingContext.closeConfirmationRequested && closingContext.hasPendingQuitChanges)
		precondition(placementController.project.timelineClip(id: newClipID)?.duration.seconds == 3.25)
		try await placementController.quitEdits.apply()
        precondition(placementController.project.timelineClip(id: newClipID)?.duration.seconds == 4.5)
        precondition(!closingContext.hasPendingQuitChanges)
        closingController.close()
        print("PASS: close review sees uncommitted field text and quit save applies it to the timeline image")

        var backingProject = project
        let backingTrackID = backingProject.createTrack(kind: .video, name: "Existing project picture")
        let longRange = ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 18))
        _ = try backingProject.append(asset: source, segments: [SourceSegment(sourceRange: longRange)], toTrack: backingTrackID)
        let previewStart = ProjectTime(seconds: 10)
        let previewEnd = ProjectTime(seconds: 15)
        let previewRequest = try ImagePreviewRequest.make(project: backingProject, source: source, at: previewStart,
            seconds: 5, settings: defaults)
        precondition(previewRequest.range.start == previewStart && previewRequest.range.end == previewEnd)
        precondition(previewRequest.project.duration.seconds == 18)
        precondition(previewRequest.project.track(id: backingTrackID) == backingProject.track(id: backingTrackID))
        precondition(previewRequest.project.media == backingProject.media)
        let overlay = previewRequest.project.tracks.last!.clips.last!
        precondition(overlay.visibleTimelineStart == previewStart && overlay.visibleTimelineEnd == previewEnd)
        precondition(overlay.imageAppearance == defaults)

        let actualController = ProjectController(document: ProjectDocument(project: backingProject))
        actualController.timelinePlayhead = previewStart
        let actualContext = ClipPlacementCommandContext(controller: actualController, editSelection: .asset(source.id), segments: source.sourceEdit)
        actualContext.hostWindow = window
        let actualHost = NSHostingController(rootView: ImageCuttingBoard(context: actualContext)
            .environment(\.accessibilityEnabled, true))
        window.contentViewController = actualHost
        for _ in 0..<100 {
            if actualContext.imageSourceReady { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(actualContext.imageSourceReady)
		window.simulatesKeyWindow = true
		actualContext.setKeyWindow(true)
		try await verifyImageEntry(in: actualHost.view)
		actualContext.setKeyWindow(false)
		window.simulatesKeyWindow = false
        try await Task.sleep(for: .milliseconds(100))
		precondition(sliders(actualHost.view).first?.displayValue == "5.0")
        func button(_ name: String, in root: NSView) -> NSObject? {
            accessibilityElements(in: root).first {
                read($0, "accessibilityRole") as? String == "AXButton" && read($0, "accessibilityLabel") as? String == name
            }
        }
        func activate(_ button: NSObject, name: String) {
            precondition(button.responds(to: press))
            precondition(unsafeBitCast(button.method(for: press), to: Press.self)(button, press), "\(name) could not be activated")
        }
        guard let launcher = button("Preview in Project", in: actualHost.view) else { fatalError("Preview button unavailable") }
        let setFocused = NSSelectorFromString("setAccessibilityFocused:")
        if launcher.responds(to: setFocused) {
            typealias SetFocus = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(launcher.method(for: setFocused), to: SetFocus.self)(launcher, setFocused, true)
        }
        print("Initial preview button accessibility focus:", read(launcher, "isAccessibilityFocused") as Any)
        activate(launcher, name: "Preview in Project")
        for _ in 0..<120 {
            if window.attachedSheet?.contentView != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let sheet = window.attachedSheet, let sheetView = sheet.contentView else { fatalError("Preview did not open its native sheet") }
        for _ in 0..<280 {
            sheetView.layoutSubtreeIfNeeded()
            if accessibilityElements(in: sheetView).contains(where: { read($0, "accessibilityLabel") as? String == source.name && read($0, "accessibilityRole") as? String == "AXImage" }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(accessibilityElements(in: sheetView).contains {
            read($0, "accessibilityRole") as? String == "AXImage" && read($0, "accessibilityLabel") as? String == source.name
        }, "The preview button must produce an inspectable composited image")
        guard let close = button("Close", in: sheetView) else { fatalError("Preview Close button unavailable") }
        activate(close, name: "Close preview")
        for _ in 0..<100 {
            if window.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(window.attachedSheet == nil && button("Preview in Project", in: actualHost.view) != nil)
        try await Task.sleep(for: .milliseconds(50))
        let keyboardLabel = window.firstResponder.flatMap { read($0, "accessibilityLabel") as? String }
        let returnButton = button("Preview in Project", in: actualHost.view)
        let accessibilityFocused = returnButton.flatMap { read($0, "isAccessibilityFocused") as? Bool }
        precondition(accessibilityFocused == true, "Dismissal did not return accessibility focus to Preview in Project")
        print("Preview return in inactive window: keyboard=\(keyboardLabel ?? "unreported"), accessibility=\(String(describing: accessibilityFocused))")
        precondition(actualController.project == backingProject)
        print("PASS: real Preview in Project opens and dismisses its native sheet without altering the project")

        var previewAnnouncements: [String] = []
        let previewPlayer = ProjectPlayerViewModel(announcementHandler: { previewAnnouncements.append($0) })
        previewPlayer.player.isMuted = true
        let previewHost = NSHostingController(rootView: ImageProjectPreview(project: previewRequest.project,
            urls: [source.id: url], start: previewStart, imageName: source.name, imageEnd: previewEnd,
            player: previewPlayer).environment(\.accessibilityEnabled, true))
        window.contentViewController = previewHost
        let previewView = previewHost.view
        func previewElements() -> [NSObject] { accessibilityElements(in: previewView) }
        func hasNamedImage() -> Bool {
            previewElements().contains {
                read($0, "accessibilityRole") as? String == "AXImage" &&
                read($0, "accessibilityLabel") as? String == source.name
            }
        }
        for _ in 0..<200 {
            previewView.layoutSubtreeIfNeeded()
            if previewPlayer.canControlPlayback && hasNamedImage() { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if !hasNamedImage() {
            print("Preview state:", previewPlayer.canControlPlayback, previewPlayer.currentTime.seconds, previewPlayer.errorMessage as Any)
            for element in previewElements() {
                print("Preview element:", read(element, "accessibilityRole") as Any, read(element, "accessibilityLabel") as Any, read(element, "accessibilityValue") as Any)
            }
        }
        precondition(previewPlayer.canControlPlayback && hasNamedImage(), "Preview must prepare a named project frame")
        precondition(abs(previewPlayer.currentTime.seconds - previewStart.seconds) < 0.04)
        precondition(previewPlayer.player.currentItem?.reversePlaybackEndTime == previewStart.cmTime)
        precondition(previewPlayer.player.currentItem?.forwardPlaybackEndTime == previewEnd.cmTime)
        precondition(previewPlayer.time(atPlaybackFraction: 0.5).seconds == 12.5)
        previewPlayer.seek(to: .zero)
        precondition(previewPlayer.currentTime == previewStart)
        previewPlayer.seek(toFraction: 1)
        precondition(previewPlayer.currentTime == previewEnd)
        previewPlayer.stepForward()
        precondition(previewPlayer.currentTime == previewEnd)
        previewPlayer.goToStart()
        precondition(previewPlayer.currentTime == previewStart)
        previewPlayer.stepBackward()
        precondition(previewPlayer.currentTime == previewStart)
        try await Task.sleep(for: .milliseconds(100))
        print("PASS: image preview seeks and steps within 10 to 15 seconds, with matching AVPlayer boundaries")

        precondition(previewElements().contains {
            read($0, "accessibilityRole") as? String == "AXSlider" &&
            read($0, "accessibilityIdentifier") as? String == "trimato.image-preview.playhead"
        })
		func previewSlider(_ view: NSView) -> NativePlayheadSlider.PlayheadSlider? {
			if let slider = view as? NativePlayheadSlider.PlayheadSlider { return slider }
			return view.subviews.lazy.compactMap(previewSlider).first
		}
		precondition(previewSlider(previewHost.view)?.entryFocus?.window === window)
        let transportLabels = previewElements().compactMap { read($0, "accessibilityLabel") as? String }
        precondition(transportLabels.filter { $0 == "Play" }.count == 1 && !transportLabels.contains("Pause"))
        for label in ["Step backward one frame", "Step forward one frame", "Skip back 10 seconds", "Skip forward 10 seconds"] {
            precondition(transportLabels.contains(label), "Preview missing \(label)")
        }

        func previewKey(_ character: String, _ code: UInt16, windowNumber: Int? = nil) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber ?? window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
        }
        func waitForPlayback(_ playing: Bool) async throws {
            for _ in 0..<40 {
                if previewPlayer.isPlaying == playing { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            preconditionFailure("Preview playback did not reach the requested state")
        }
        precondition(window.makeFirstResponder(nil))
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49)) != nil)
        window.simulatesKeyWindow = true
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49, windowNumber: 0)) != nil)
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("i", 34)) != nil)
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49)) == nil)
        try await waitForPlayback(true)
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("k", 40)) == nil)
        try await waitForPlayback(false)
        precondition(previewPlayer.player.rate == 0)
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("l", 37)) == nil)
        try await waitForPlayback(true)
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("j", 38)) == nil)
        precondition(previewPlayer.player.rate < 0, "J did not reverse playback")
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("k", 40)) == nil)
        try await waitForPlayback(false)
        let timecode = previewPlayer.currentTimecodeForAnnouncement
        let announcementCount = previewAnnouncements.count
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("t", 17)) == nil)
        precondition(Array(previewAnnouncements.dropFirst(announcementCount)) == [timecode])
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("\u{F703}", 124)) == nil)
        previewPlayer.seek(to: ProjectTime(seconds: 14.75))
        try await Task.sleep(for: .milliseconds(100))
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49)) == nil)
        try await waitForPlayback(true)
        for _ in 0..<100 {
            if previewPlayer.player.rate == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(previewPlayer.player.rate == 0 && abs(previewPlayer.player.currentTime().seconds - 15) < 0.06,
            "Forward playback did not stop at 15 seconds")
        previewPlayer.seek(to: ProjectTime(seconds: 10.25))
        try await Task.sleep(for: .milliseconds(100))
        precondition(previewPlayer.handleEditorKeyEvent(previewKey("j", 38)) == nil)
        try await waitForPlayback(true)
        for _ in 0..<100 {
            if previewPlayer.player.rate == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(previewPlayer.player.rate == 0 && abs(previewPlayer.player.currentTime().seconds - 10) < 0.06,
            "Reverse playback did not stop at 10 seconds")
        print("PASS: muted forward and reverse playback stop at the image preview boundaries")
        window.contentViewController = NSHostingController(rootView: EmptyView())
        try await Task.sleep(for: .milliseconds(50))
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49)) != nil)
        window.simulatesKeyWindow = false
        precondition(previewPlayer.player.rate == 0)
        print("PASS: native preview image and transport, scoped playback shortcuts, and shortcut release on dismissal")
        var missingProject = project
        missingProject.media[0].bookmarkData = nil
        missingProject.media[0].originalPath = directory.appendingPathComponent("Missing.png").path
        let missingController = ProjectController(document: ProjectDocument(project: missingProject))
        let missingContext = ClipPlacementCommandContext(controller: missingController, editSelection: .asset(source.id), segments: source.sourceEdit)
        let missingHost = NSHostingController(rootView: ImageCuttingBoard(context: missingContext)
            .environment(\.accessibilityEnabled, true))
        window.contentViewController = missingHost
        try await Task.sleep(for: .milliseconds(100))
        let recoveryMessages = accessibilityElements(in: missingHost.view).compactMap { read($0, "accessibilityValue") as? String }
		precondition(trackEnabled(in: missingHost.view))
        precondition(recoveryMessages.contains { $0.contains("Relink") && $0.contains("Project Source") })
        precondition(!missingContext.canPlace && missingContext.place(.append, onTrack: track) == nil)
        precondition(missingController.project == missingProject)
        print("PASS: unresolved images explain recovery and block placement")

        let legacyData = Data(##"{"choice":"custom","customHex":"#123456"}"##.utf8)
        let legacyColor = try JSONDecoder().decode(TextGeneratorColor.self, from: legacyData)
        let generatorState = GeneratorColorCheckState(color: legacyColor)
        let generatorHost = NSHostingController(rootView: GeneratorColorCheckHost(state: generatorState)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(preferences))
        window.contentViewController = generatorHost
        try await Task.sleep(for: .milliseconds(100))
        let generatorFields = nativeFields(generatorHost.view)
        precondition(generatorFields.map(\.stringValue) == ["18", "52", "86"])
        let generatorLabels = accessibilityElements(in: generatorHost.view).compactMap { read($0, "accessibilityValue") as? String }
        precondition(generatorLabels.filter { ["Outline Red", "Outline Green", "Outline Blue"].contains($0) } ==
            ["Outline Red", "Outline Green", "Outline Blue"])
        precondition(generatorState.color == legacyColor)
        for invalid in ["", "256", "-1", "1.5"] {
            try await type(invalid, in: generatorFields[0], window: window)
            precondition(generatorState.color.rgb == nil, "Invalid RGB entry was accepted")
        }
        for (field, value) in zip(generatorFields, ["255", "0", "125"]) {
            try await type(value, in: field, window: window)
        }
        guard let (red, green, blue) = generatorState.color.rgb else { fatalError("Valid RGB color unavailable") }
        precondition(red == 1 && green == 0 && blue == 125.0 / 255)
        let savedColor = try JSONDecoder().decode(TextGeneratorColor.self, from: JSONEncoder().encode(generatorState.color))
        precondition(savedColor == generatorState.color)
        print("PASS: generator RGB fields have contextual labels, reject invalid input, and preserve saved color compatibility")

        preferences.set(ColorEntryFormat.hsl.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        try await Task.sleep(for: .milliseconds(100))
        precondition(generatorState.color == savedColor, "A format change altered a saved color")
        let hslLabels = accessibilityElements(in: generatorHost.view).compactMap { read($0, "accessibilityValue") as? String }
        precondition(hslLabels.filter { ["Outline Hue in Degrees", "Outline Saturation in Percent", "Outline Lightness in Percent"].contains($0) } ==
            ["Outline Hue in Degrees", "Outline Saturation in Percent", "Outline Lightness in Percent"])
        let hslFields = nativeFields(generatorHost.view)
        precondition(hslFields.count == 3)
        for invalid in ["361", "40junk"] {
            try await type(invalid, in: hslFields[0], window: window)
            precondition(generatorState.color.invalidInput == .hue)
        }
        let decimalHue = 120.5.formatted(.number.grouping(.never))
        try await type(decimalHue, in: hslFields[0], window: window)
        precondition(generatorState.color.invalidInput == nil)
        for (field, value) in zip(hslFields, ["120", "100", "50"]) {
            try await type(value, in: field, window: window)
        }
        precondition(generatorState.color.hex == "00FF00")
        let greenColor = generatorState.color
        preferences.set(ColorEntryFormat.hexadecimal.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        try await Task.sleep(for: .milliseconds(100))
        precondition(generatorState.color == greenColor)
        precondition(nativeFields(generatorHost.view).map(\.stringValue) == ["00FF00"])
        let hexField = nativeFields(generatorHost.view)[0]
        try await type("#8040C0", in: hexField, window: window)
        precondition(generatorState.color.hex == "8040C0")
        preferences.set(ColorEntryFormat.rgb.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        try await Task.sleep(for: .milliseconds(100))
        precondition(nativeFields(generatorHost.view).map(\.stringValue) == ["128", "64", "192"])
        precondition(generatorState.color.hex == "8040C0")

        precondition(ColorEntryFormat.allCases == [.rgb, .hsl, .hexadecimal])

        sourceContext.imageDraft?.imageTransparent = false
        sourceContext.imageDraft?.imageBackground = ImageBackgroundColor(red: 0.12345, green: 0.45678, blue: 0.78901)
        window.contentViewController = boardController
        try await Task.sleep(for: .milliseconds(100))
        let originalColor = sourceContext.imageDraft?.imageBackground
        preferences.set(ColorEntryFormat.hsl.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        try await Task.sleep(for: .milliseconds(100))
        precondition(sourceContext.imageDraft?.imageBackground == originalColor)
        precondition(visibleText().contains("Hue in Degrees") && !visibleText().contains("Red"))
        let imageHSL = nativeFields(board)
		for (field, value) in zip(imageHSL, ["240", "100", "50"]) {
            try await type(value, in: field, window: window)
        }
        precondition(sourceContext.prepareImageInput())
        precondition(sourceContext.imageDraft?.imageBackground == ImageBackgroundColor(red: 0, green: 0, blue: 1))
        preferences.set(ColorEntryFormat.hexadecimal.rawValue, forKey: AppPreferenceKey.colorEntryFormat)
        try await Task.sleep(for: .milliseconds(100))
        precondition(visibleText().contains("Background Color Hexadecimal") && !visibleText().contains("Hue in Degrees"))
		let imageHex = nativeFields(board)[0]
        precondition(imageHex.stringValue == "0000FF")
        try await type("FF8000", in: imageHex, window: window)
        precondition(sourceContext.prepareImageInput())
        precondition(sourceContext.imageDraft?.imageBackground == ImageBackgroundColor(red: 1, green: 128.0 / 255, blue: 0))
        print("PASS: live format switches preserve colors and both editors accept HSL and hexadecimal")

        let finalForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        precondition(!NSApp.isActive && finalForeground != ProcessInfo.processInfo.processIdentifier)
        if foreground != finalForeground { print("The foreground changed between other apps during this check.") }
        print("PASS: native Project Source image icon, button role, accessible Image value, and no test-app activation")

    }
}
