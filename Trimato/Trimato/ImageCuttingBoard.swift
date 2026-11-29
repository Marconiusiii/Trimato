import AppKit
import AVFoundation
import CoreImage
import SwiftUI

struct ImageCuttingBoard: View {
    @ObservedObject var context: ClipPlacementCommandContext
    @State private var preview: NSImage?
    @State private var previewProject: TrimatoProject?
    @State private var showingPreview = false
    @State private var trackID: UUID?
    private var controller: ProjectController { context.controller }
    private var asset: MediaAssetRecord? { controller.asset(for: context.editSelection) }
    private var appearance: Binding<ImageAppearance> {
        Binding(get: { context.imageDraft ?? ImageAppearance() }, set: { context.imageDraft = $0 })
    }
    private var frameSize: CGSize {
        if let width = controller.project.format.width, let height = controller.project.format.height { return CGSize(width: width, height: height) }
        let width = asset?.naturalWidth ?? 1920, height = asset?.naturalHeight ?? 1080
        let scale = min(1.0, 8192.0 / Double(max(width, height)))
        return CGSize(width: max(2, Int(Double(width) * scale) / 2 * 2), height: max(2, Int(Double(height) * scale) / 2 * 2))
    }
    private struct PreviewIdentity: Equatable {
        let asset: MediaAssetRecord?
        let appearance: ImageAppearance?
        let size: CGSize
    }
    private var imageSize: CGSize { CGSize(width: asset?.naturalWidth ?? 1920, height: asset?.naturalHeight ?? 1080) }
    private var tracks: [TimelineTrack] { controller.project.orderedTimelineTracks.filter { $0.kind == .video } }

    var body: some View {
        VStack(alignment: .leading) {
            Text("Image Cutting Board").font(.headline).accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    if let preview {
                        Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 180).accessibilityLabel(asset?.name ?? "Image")
                    }
                    TextField("Duration in Seconds", value: $context.imageSeconds, format: .number)
                    Toggle("Transparent Background", isOn: Binding(get: { appearance.wrappedValue.imageTransparent ?? true }, set: { appearance.wrappedValue.imageTransparent = $0 }))
                    if appearance.wrappedValue.imageTransparent == false {
                        ColorPicker("Background Color", selection: Binding(get: {
                            let color = appearance.wrappedValue.imageBackground ?? .black
                            return Color(red: color.red, green: color.green, blue: color.blue)
                        }, set: { color in
                            if let rgb = NSColor(color).usingColorSpace(.sRGB) {
                                appearance.wrappedValue.imageBackground = ImageBackgroundColor(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
                            }
                        }), supportsOpacity: false)
                    }
                    Picker("Sizing", selection: Binding(get: { appearance.wrappedValue.imageSizing ?? .fit }, set: { appearance.wrappedValue.imageSizing = $0 })) {
                        ForEach(ImageAppearance.ImageSizing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Position", selection: appearance.position) {
                        ForEach(ImagePosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 12) {
                    valueSlider("Scale", value: Binding(get: { appearance.wrappedValue.scale }, set: {
                        appearance.wrappedValue.setScale($0, imageSize: imageSize, frame: CGRect(origin: .zero, size: frameSize), still: true)
                    }), range: 0...400, unit: "percent")
                    valueSlider("Rotation", value: Binding(get: { appearance.wrappedValue.rotation ?? 0 }, set: {
                        appearance.wrappedValue.setRotation($0, imageSize: imageSize, frame: CGRect(origin: .zero, size: frameSize))
                    }), range: -180...180, unit: "degrees")
                    Toggle("Flip Horizontally", isOn: Binding(get: { appearance.wrappedValue.flippedHorizontally ?? false }, set: { appearance.wrappedValue.flippedHorizontally = $0 }))
                    valueSlider("Horizontal Offset", value: appearance.horizontal, range: -200...200, unit: "percent")
                    valueSlider("Vertical Offset", value: appearance.vertical, range: -200...200, unit: "percent")
                    valueSlider("Opacity", value: appearance.opacity, range: 0...100, unit: "percent")
                    Picker("Blend Mode", selection: appearance.blend) {
                        ForEach(ImageAppearance.Blend.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button("Reset Values") { context.imageDraft = ImageAppearance() }
                    Button("Preview in Project", action: makePreview)
                    if context.isTimelineEntry {
                        Button("Update Image") { _ = context.performUpdate() }
                    }
                    Picker("Video Track", selection: $trackID) {
                        ForEach(tracks) { Text($0.name).tag(Optional($0.id)) }
                    }
                    HStack {
                        Button("Append") { place(.append) }
                        Menu("Add at Playhead") {
                            Button("Insert and Split") { place(.insert) }
                            Button("Insert and Replace") { place(.replaceRemainder) }
                        }
                    }.disabled(trackID == nil)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                ContextualHelpButton(topic: .clipEditor)
                Spacer()
                Button("Close") { context.hostWindow?.performClose(nil) }
            }
        }.padding()
        .onAppear {
            trackID = tracks.first(where: { $0.id == controller.activeTimelineTrackID })?.id ?? tracks.first?.id
            context.finishOpening()
        }
        .task(id: PreviewIdentity(asset: asset, appearance: context.imageDraft, size: frameSize)) {
            guard let asset, let source = controller.resolveURL(for: asset) else { return }
            do {
                let image = try await StillImageRenderer.preview(source: source, settings: appearance.wrappedValue, size: frameSize)
                try Task.checkCancellation()
                preview = NSImage(cgImage: image, size: .zero)
            } catch { if !Task.isCancelled { report(error) } }
        }
        .sheet(isPresented: $showingPreview) {
            if let previewProject { ImageProjectPreview(project: previewProject, urls: controller.resolvedMediaURLs(), start: controller.timelinePlayhead) }
        }
    }

    private func valueSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String) -> some View {
        HStack {
            Slider(value: value, in: range) { Text(title) }
                .accessibilityValue("\(value.wrappedValue.formatted(.number.precision(.fractionLength(0...1)))) \(unit)")
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(0...1))) + " " + unit)
                .accessibilityHidden(true)
        }
    }
    private func report(_ error: Error) { context.presentedError = ProjectPresentedError(title: "Could Not Prepare Image", message: error.localizedDescription) }
    private func place(_ action: PlacementAction) {
        guard let trackID else { return }
        do { try controller.placeImage(editing: context.editSelection, settings: appearance.wrappedValue, seconds: context.imageSeconds, placement: action, trackID: trackID) }
        catch { report(error) }
    }
    private func makePreview() {
        do {
            try StillImageRenderer.validate(seconds: context.imageSeconds, settings: appearance.wrappedValue)
            var project = controller.project
            if context.isTimelineEntry {
                try project.updateImage(editing: context.editSelection, settings: appearance.wrappedValue, seconds: context.imageSeconds)
            } else if var source = asset, let trackID {
                source.duration = ProjectTime(seconds: context.imageSeconds)
                let ranges = [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: source.duration))]
                let id = try project.insert(asset: source, segments: ranges, at: controller.timelinePlayhead, onTrack: trackID)
                try project.updateImage(editing: .timelineClip(id), settings: appearance.wrappedValue, seconds: context.imageSeconds)
            }
            previewProject = project; showingPreview = true
        } catch { report(error) }
    }
}

private struct ImageProjectPreview: View {
    let project: TrimatoProject
    let urls: [UUID: URL]
    let start: ProjectTime
    @StateObject private var player = ProjectPlayerViewModel()
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack {
            Text("Image Preview").font(.headline).accessibilityAddTraits(.isHeader)
            VideoPlayerView(player: player.player).frame(width: 640, height: 360).accessibilityHidden(true)
            if player.isPreparing { ProgressView("Preparing Preview") }
            if let error = player.errorMessage { Text(error) }
            HStack {
                Button("Play") { player.player.play() }.disabled(!player.canControlPlayback)
                Button("Pause") { player.player.pause() }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding()
        .onAppear { player.prepare(project: project, mediaURLs: urls, initialTime: start) }
        .onDisappear { player.player.pause(); player.cancelPreparation() }
    }
}

extension StillImageRenderer {
    @concurrent static func preview(source: URL, settings: ImageAppearance, size: CGSize) async throws -> CGImage {
        let image = settings.applyStill(try decode(source), rect: CGRect(origin: .zero, size: size))
        let factor = min(1, 1200 / max(size.width, size.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        guard let cg = CIContext(options: [.cacheIntermediates: false]).createCGImage(scaled, from: scaled.extent) else {
            throw MediaSourceError.unreadable("Could not prepare the image preview. Reopen the image.")
        }
        return cg
    }
}
