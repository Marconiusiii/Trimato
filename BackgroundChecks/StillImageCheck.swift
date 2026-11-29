import AppKit
import SwiftUI
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import Trimato

@MainActor final class MetadataWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
struct SourceMetadataHost: View {
    @ObservedObject var controller: ProjectController
    @State private var selection: ProjectSourceItemID?
    var body: some View {
        ProjectSourceOutlineView(controller: controller, selection: $selection, openClipEditor: { _ in },
            requestNewFolder: {}, requestRenameFolder: { _ in }, requestDeleteAsset: { _ in },
            requestNewTrack: { _, _ in }, focusRequest: ProjectSourceFocusRequest())
    }
}

@main struct StillImageCheck {
    @MainActor static func main() async throws {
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
        precondition(source.image != nil && source.duration.seconds == 5 && !source.hasAudio && source.hasVideo)
        precondition(source.mediaKind == .image && source.mediaKind.symbol == "photo")
        precondition(MediaSelection.isSupportedMedia(url))
        precondition(!MediaSelection.isSupportedMedia(directory.appendingPathComponent("graphic.svg")))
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
        blue.width = 64; blue.height = 64; blue.duration = ProjectTime(seconds: 0.5)
        let blueSource = blue.assetRecord()
        var blended = reopened
        blended.media.append(blueSource)
        let blueClip = TimelineClip(assetID: blueSource.id, name: "Blue", segments: blueSource.sourceEdit)
        blended.tracks.insert(TimelineTrack(name: "Background", kind: .video, role: .primaryVideo, clips: [blueClip]), at: 0)
        var colors: [ImageAppearance.Blend: [UInt8]] = [:]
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
        print("Blend sample values: \(colors)")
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
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = MetadataWindow(contentRect: NSRect(x: -20000, y: -20000, width: 500, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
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
                        foundImage = true
                    }
                }
            }
            if foundImage { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(foundImage, "Image source was not available in the native outline")
        let board = NSHostingView(rootView: ImageCuttingBoard(context: sourceContext))
        board.frame = NSRect(x: 0, y: 0, width: 740, height: 580)
        window.contentView = board
        board.layoutSubtreeIfNeeded()
        func containsScrollView(_ view: NSView) -> Bool {
            view is NSScrollView || view.subviews.contains(where: containsScrollView)
        }
        precondition(!containsScrollView(board), "Image Cutting Board contains a scroll area")
        precondition(board.fittingSize.height <= 580, "Image controls exceed the editor minimum height")
        print("PASS: Image Cutting Board uses no native scroll area and fits the editor minimum height")
        precondition(!NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground)
        print("PASS: native Project Source image icon, button role, accessible Image value, and unchanged foreground app")

    }
}
