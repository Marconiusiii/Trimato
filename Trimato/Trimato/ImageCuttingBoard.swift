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
    @State private var numericEdits: [NumericField: String] = [:]
    @FocusState private var focusedField: NumericField?
    @Namespace private var numericLabels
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
        VStack(alignment: .leading, spacing: 4) {
            Text("Image Cutting Board").font(.headline).accessibilityAddTraits(.isHeader)
            if let preview {
                Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit)
                    .frame(height: 48).accessibilityLabel(asset?.name ?? "Image")
            }
            Form {
                numericField(.duration)
                Picker("Sizing", selection: Binding(get: { appearance.wrappedValue.imageSizing ?? .fit }, set: { appearance.wrappedValue.imageSizing = $0 })) {
                    ForEach(ImageAppearance.ImageSizing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Position", selection: appearance.position) {
                    ForEach(ImagePosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                numericField(.scale)
                numericField(.horizontalOffset)
                numericField(.verticalOffset)
                numericField(.rotation)
                Toggle("Flip Horizontally", isOn: Binding(get: { appearance.wrappedValue.flippedHorizontally ?? false }, set: { appearance.wrappedValue.flippedHorizontally = $0 }))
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
                numericField(.opacity)
                Picker("Blend Mode", selection: appearance.blend) {
                    ForEach(ImageAppearance.Blend.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.columns)
            Button("Reset Values") {
                guard commitNumericEdits() else { return }
                context.imageDraft = ImageAppearance()
            }
            Button("Preview in Project", action: makePreview)
            if context.isTimelineEntry {
                Button("Update Image") { if commitNumericEdits() { _ = context.performUpdate() } }
            }
            Picker("Video Track", selection: $trackID) {
                ForEach(tracks) { Text($0.name).tag(Optional($0.id)) }
            }
            Button("Append") { place(.append) }.disabled(trackID == nil)
            Menu("Add at Playhead") {
                Button("Insert and Split") { place(.insert) }
                Button("Insert and Replace") { place(.replaceRemainder) }
            }.disabled(trackID == nil)
            ContextualHelpButton(topic: .clipEditor)
            Button("Close") {
                if !context.isTimelineEntry || commitNumericEdits() {
                    context.hostWindow?.performClose(nil)
                }
            }
        }
        .pickerStyle(.menu)
        .padding()
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: focusedField) { previous, _ in
            if let previous { _ = commitNumericEdit(previous) }
        }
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

    private enum NumericField: String, CaseIterable {
        case duration = "Duration"
        case scale = "Scale"
        case horizontalOffset = "Horizontal Offset"
        case verticalOffset = "Vertical Offset"
        case rotation = "Rotation"
        case opacity = "Opacity"

        var range: ClosedRange<Double> {
            switch self {
            case .duration: 0.01...86400
            case .scale: 0...400
            case .horizontalOffset, .verticalOffset: -200...200
            case .rotation: -180...180
            case .opacity: 0...100
            }
        }

        var unit: String {
            switch self {
            case .duration: " s"
            case .rotation: "°"
            default: "%"
            }
        }
    }

    private static let formatters = Dictionary(uniqueKeysWithValues: NumericField.allCases.map { field in
        let formatter = NumberFormatter()
        if field.unit == "%" {
            formatter.numberStyle = .percent
            // Image settings store percentage points.
            formatter.multiplier = 1
        } else {
            formatter.numberStyle = .decimal
            formatter.positiveSuffix = field.unit
            formatter.negativeSuffix = field.unit
        }
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 6
        return (field, formatter)
    })

    private func value(for field: NumericField) -> Binding<Double> {
        let frame = CGRect(origin: .zero, size: frameSize)
        switch field {
        case .duration: return $context.imageSeconds
        case .scale:
            return Binding(get: { appearance.wrappedValue.scale }, set: {
                appearance.wrappedValue.setScale($0, imageSize: imageSize, frame: frame, still: true)
            })
        case .horizontalOffset: return appearance.horizontal
        case .verticalOffset: return appearance.vertical
        case .rotation:
            return Binding(get: { appearance.wrappedValue.rotation ?? 0 }, set: {
                appearance.wrappedValue.setRotation($0, imageSize: imageSize, frame: frame)
            })
        case .opacity: return appearance.opacity
        }
    }

    private func formattedValue(_ field: NumericField) -> String {
        Self.formatters[field]!.string(from: NSNumber(value: value(for: field).wrappedValue)) ?? ""
    }

    private func numericField(_ field: NumericField) -> some View {
        LabeledContent {
            HStack {
                TextField(field.rawValue, text: Binding(
                    get: { numericEdits[field] ?? formattedValue(field) },
                    set: { numericEdits[field] = $0 }
                ), prompt: Text(""))
                .labelsHidden()
                .accessibilityLabeledPair(role: .content, id: field, in: numericLabels)
                .frame(minWidth: 120)
                .focused($focusedField, equals: field)
                .onSubmit { _ = commitNumericEdit(field) }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
                    guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                    step(field, by: key.key == .upArrow ? 1 : -1)
                    return .handled
                }
                Stepper("\(field.rawValue) adjustment", onIncrement: {
                    step(field, by: 1)
                }, onDecrement: {
                    step(field, by: -1)
                })
                .labelsHidden()
                // The editable field also adjusts with Up and Down.
                .accessibilityHidden(true)
            }
        } label: {
            Text(field.rawValue)
                .accessibilityLabeledPair(role: .label, id: field, in: numericLabels)
        }
    }

    @discardableResult
    private func commitNumericEdit(_ field: NumericField) -> Bool {
        guard let edit = numericEdits[field] else { return true }
        let formatter = Self.formatters[field]!
        let input = edit.trimmingCharacters(in: .whitespacesAndNewlines)
        // The system formatter parses the unit when supplied. Try the locale's
        // suffix as well so users can enter a plain number.
        let suffix = input.hasPrefix(formatter.minusSign) ? formatter.negativeSuffix : formatter.positiveSuffix
        guard let number = (formatter.number(from: input) ?? formatter.number(from: input + (suffix ?? "")))?.doubleValue,
              field.range.contains(number) else {
            context.presentedError = ProjectPresentedError(title: "Invalid \(field.rawValue)",
                message: "Enter a value from \(formatter.string(from: NSNumber(value: field.range.lowerBound)) ?? "") to \(formatter.string(from: NSNumber(value: field.range.upperBound)) ?? "").")
            return false
        }
        value(for: field).wrappedValue = number
        numericEdits[field] = nil
        return true
    }

    private func commitNumericEdits() -> Bool {
        NumericField.allCases.allSatisfy { commitNumericEdit($0) }
    }

    private func step(_ field: NumericField, by amount: Double) {
        guard commitNumericEdit(field) else { return }
        let binding = value(for: field)
        binding.wrappedValue = min(max(binding.wrappedValue + amount, field.range.lowerBound), field.range.upperBound)
    }

    private func report(_ error: Error) { context.presentedError = ProjectPresentedError(title: "Could Not Prepare Image", message: error.localizedDescription) }
    private func place(_ action: PlacementAction) {
        guard let trackID, commitNumericEdits() else { return }
        do { try controller.placeImage(editing: context.editSelection, settings: appearance.wrappedValue, seconds: context.imageSeconds, placement: action, trackID: trackID) }
        catch { report(error) }
    }
    private func makePreview() {
        guard commitNumericEdits() else { return }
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
