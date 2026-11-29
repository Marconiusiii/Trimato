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
        if !CommandLine.arguments.contains("--controls-only") {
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
        }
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
        let boardController = NSHostingController(rootView: ImageCuttingBoard(context: sourceContext).environment(\.accessibilityEnabled, true))
        let board = boardController.view
        board.frame = NSRect(x: 0, y: 0, width: 740, height: 580)
        window.contentViewController = boardController
        board.layoutSubtreeIfNeeded()
        func containsScrollView(_ view: NSView) -> Bool {
            view is NSScrollView || view.subviews.contains(where: containsScrollView)
        }
        precondition(!containsScrollView(board), "Image Cutting Board contains a scroll area")
        try await Task.sleep(for: .milliseconds(100))
        board.layoutSubtreeIfNeeded()
        precondition(window.contentMinSize.height >= board.fittingSize.height, "Native window minimum does not accommodate the image controls")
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
        let fields = accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXTextField" }
        precondition(fields.count == 6, "Expected six editable accessibility fields, found \(fields.count)")
        func nativeFields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? view.subviews.flatMap(nativeFields)
        }
        let native = nativeFields(board)
        precondition(native.count == 6)
        let expectedLabels = ["Duration", "Scale", "Horizontal Offset", "Vertical Offset", "Rotation", "Opacity"]
        let labelValues = accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXStaticText" }.compactMap { element -> String? in
            let value = read(element, "accessibilityValue")
            return (value as? NSAttributedString)?.string ?? value as? String
        }
        print("Visible field labels: \(labelValues)")
        precondition(expectedLabels.allSatisfy { labelValues.contains($0) }, "A visible field label is missing")
        let fieldLabels = labelValues.filter { expectedLabels.contains($0) }
        precondition(fieldLabels == expectedLabels, "Numeric field labels are out of order")
        let positions = native.map { $0.convert($0.bounds, to: board).midY }
        precondition(zip(positions, positions.dropFirst()).allSatisfy { $0 < $1 }, "Numeric fields are not in vertical order")
        window.recalculateKeyViewLoop()
        var keyView: NSView? = native.first
        var visitedKeys = Set<ObjectIdentifier>(), keyboardFields: [ObjectIdentifier] = []
        while let current = keyView, visitedKeys.insert(ObjectIdentifier(current)).inserted {
            if native.contains(where: { $0 === current }) { keyboardFields.append(ObjectIdentifier(current)) }
            keyView = current.nextValidKeyView
        }
        precondition(keyboardFields == native.map(ObjectIdentifier.init), "Keyboard field order differs from visual order")
        print("PASS: all six visible labels and the native keyboard field order match the linear layout")

        let entries = ["2.75", "125.5", "-12.25", "18.75", "45.25", "63.5"]
        let units = [" s", "%", "%", "%", "°", "%"]
        for includesUnit in [false, true] {
            for (index, number) in entries.enumerated() {
                let entry = number + (includesUnit ? units[index] : "")
                let field = native[index]
                precondition(window.makeFirstResponder(field))
                guard let editor = field.currentEditor() as? NSTextView else { fatalError("Native field editor unavailable") }
                editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
                for character in entry {
                    editor.insertText(String(character), replacementRange: editor.selectedRange())
                    try await Task.sleep(for: .milliseconds(25))
                }
                precondition(editor.string == entry, "Text changed before commit: expected \(entry), got \(editor.string)")
                precondition(window.makeFirstResponder(nil))
                try await Task.sleep(for: .milliseconds(20))
                let actual: Double
                switch index {
                case 0: actual = sourceContext.imageSeconds
                case 1: actual = sourceContext.imageDraft!.scale
                case 2: actual = sourceContext.imageDraft!.horizontal
                case 3: actual = sourceContext.imageDraft!.vertical
                case 4: actual = sourceContext.imageDraft!.rotation!
                default: actual = sourceContext.imageDraft!.opacity
                }
                precondition(abs(actual - Double(number)!) < 0.00001, "Typed value did not reach image settings: \(entry), got \(actual)")
                let displayed = field.stringValue
                precondition(displayed.hasSuffix(units[index]), "Field is missing its unit: \(displayed)")
                let accessible = field.cell?.accessibilityValue() as? String
                precondition(accessible == displayed, "Accessible field value does not include the displayed unit")
            }
        }
        print("PASS: six native fields accept numbers with or without units and expose formatted values with units")
        let scaleField = native[1]
        precondition(window.makeFirstResponder(scaleField))
        guard let scaleEditor = scaleField.currentEditor() as? NSTextView else { fatalError("Scale editor unavailable") }
        scaleEditor.setSelectedRange(NSRange(location: 0, length: (scaleEditor.string as NSString).length))
        for digit in ["2", "5"] {
            scaleEditor.insertText(digit, replacementRange: scaleEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(scaleEditor.string == "25")
        func sendArrow(_ character: String, keyCode: UInt16) async throws {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: keyCode)!
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(25))
        }
        try await sendArrow("\u{F700}", keyCode: 126)
        precondition(sourceContext.imageDraft?.scale == 26, "Up Arrow did not adjust the focused field")
        try await sendArrow("\u{F701}", keyCode: 125)
        precondition(sourceContext.imageDraft?.scale == 25, "Down Arrow did not adjust the focused field")
        let steppers = accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXIncrementor" }
        precondition(steppers.isEmpty, "Found \(steppers.count) separate accessibility steppers")
        precondition(accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXTextField" }.count == 6)
        print("PASS: six editable accessibility fields and no separate stepper stops")
        let opacityField = native[5]
        precondition(window.makeFirstResponder(opacityField))
        guard let opacityEditor = opacityField.currentEditor() as? NSTextView else { fatalError("Opacity editor unavailable") }
        opacityEditor.setSelectedRange(NSRange(location: 0, length: (opacityEditor.string as NSString).length))
        for digit in ["2", "5"] {
            opacityEditor.insertText(digit, replacementRange: opacityEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(window.makeFirstResponder(nil))
        try await Task.sleep(for: .milliseconds(25))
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
        precondition(nativeFields(board).count == 6, "Named color should require no extra text field")
        let namedMenus = accessibilityElements().filter { read($0, "accessibilityRole") as? String == "AXPopUpButton" }
        print("Named color menu values:", namedMenus.map { String(describing: read($0, "accessibilityValue")) })
        precondition(namedMenus.contains {
            let value = read($0, "accessibilityValue")
            return ((value as? NSAttributedString)?.string ?? value as? String) == "Black"
        }, "Background color must expose its selected name")
        sourceContext.imageDraft?.imageBackground = ImageBackgroundColor(red: 18.0 / 255, green: 52.0 / 255, blue: 86.0 / 255)
        try await Task.sleep(for: .milliseconds(100))
        guard let hexField = nativeFields(board).first(where: { $0.stringValue == "123456" }) else {
            fatalError("Saved custom color did not populate the hexadecimal field")
        }
        precondition(visibleText().contains("Background Color Hexadecimal"))
        precondition(nativeFields(board)[5] === hexField, "Hexadecimal field must precede Opacity")
        precondition(window.makeFirstResponder(hexField))
        guard let hexEditor = hexField.currentEditor() as? NSTextView else { fatalError("Hexadecimal editor unavailable") }
        hexEditor.setSelectedRange(NSRange(location: 0, length: (hexEditor.string as NSString).length))
        for character in "#1a2B3c" {
            hexEditor.insertText(String(character), replacementRange: hexEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(hexEditor.string == "#1a2B3c", "Custom color changed during typing")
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
        precondition(appendedAppearance?.imageBackground == ImageBackgroundColor(red: 26.0 / 255, green: 43.0 / 255, blue: 60.0 / 255),
                     "Append lost the pending hexadecimal background color")
        print("PASS: background color exposes its selected name, restores saved custom values, and appends the typed color")
        print("PASS: field arrows adjust the typed value, and Append commits a pending edit")
        precondition(!accessibilityElements().contains { read($0, "accessibilityRole") as? String == "AXSlider" })
        print("PASS: Image Cutting Board contains native numeric fields and no sliders or scroll area")
        guard let reset = accessibilityElements().first(where: {
            read($0, "accessibilityRole") as? String == "AXButton" && read($0, "accessibilityLabel") as? String == "Reset Values"
        }) else { fatalError("Reset Values button unavailable") }
        let priorDuration = sourceContext.imageSeconds
        precondition(unsafeBitCast(reset.method(for: press), to: Press.self)(reset, press))
        try await Task.sleep(for: .milliseconds(25))
        precondition(sourceContext.imageDraft == ImageAppearance() && sourceContext.imageSeconds == priorDuration)
        print("PASS: resetting image settings preserves duration")

        var previewAnnouncements: [String] = []
        let previewPlayer = ProjectPlayerViewModel(announcementHandler: { previewAnnouncements.append($0) })
        previewPlayer.player.isMuted = true
        let previewStart = ProjectTime(seconds: 0.1)
        let previewHost = NSHostingController(rootView: ImageProjectPreview(project: placementController.project,
            urls: [source.id: url], start: previewStart, imageName: source.name,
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
        precondition(previewElements().contains {
            read($0, "accessibilityRole") as? String == "AXSlider" &&
            read($0, "accessibilityIdentifier") as? String == "trimato.image-preview.playhead"
        })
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
        window.contentViewController = NSHostingController(rootView: EmptyView())
        try await Task.sleep(for: .milliseconds(50))
        precondition(previewPlayer.handleEditorKeyEvent(previewKey(" ", 49)) != nil)
        window.simulatesKeyWindow = false
        precondition(previewPlayer.player.rate == 0)
        print("PASS: native preview image and transport, scoped playback shortcuts, and shortcut release on dismissal")
        precondition(!NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground)
        print("PASS: native Project Source image icon, button role, accessible Image value, and unchanged foreground app")

    }
}
