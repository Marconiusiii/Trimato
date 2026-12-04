import AppKit
import AVFoundation
import CoreImage
import SwiftUI

struct ImageCuttingBoard: View {
    @ObservedObject var context: ClipPlacementCommandContext
    @ObservedObject private var controller: ProjectController
    @ObservedObject private var mediaFiles: ProjectMediaFiles
    @State private var readyAsset: MediaAssetRecord?
    @State private var loadFailed = false
    @State private var preview: NSImage?
    @State private var previewRequest: ImagePreviewRequest?
    @State private var customBackgroundSelected = false
    @AppStorage(AppPreferenceKey.colorEntryFormat) private var colorEntryFormat = ColorEntryFormat.rgb
    @State private var backgroundColorInput: CustomColorInput?
    @State private var backgroundColorPending = false
    @FocusState private var backgroundColorFocus: ColorEntryField?
    @State private var numericEdits: [NumericField: String] = [:]
    @FocusState private var focusedField: NumericField?
    @Namespace private var numericLabels
    init(context: ClipPlacementCommandContext) {
        self.context = context
        self.controller = context.controller
        self.mediaFiles = context.controller.mediaFiles
    }

    private var sourceMissing: Bool {
        guard let asset else { return true }
        return mediaFiles.missingIDs.contains(asset.id)
    }

    private var sourceReady: Bool { readyAsset != nil && readyAsset == asset && !sourceMissing }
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
        let missing: Bool
    }
    private var imageSize: CGSize { CGSize(width: asset?.naturalWidth ?? 1920, height: asset?.naturalHeight ?? 1080) }
    private var tracks: [TimelineTrack] { controller.project.orderedTimelineTracks.filter { $0.kind == .video } }

    private var imageControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            if sourceMissing {
                Text("Source missing. Relink the image from Project Source.")
            } else if loadFailed {
                Text("Could not open the image. Relink it from Project Source, then reopen the Cutting Board.")
            } else if !sourceReady {
                ProgressView("Preparing Image")
            } else if let preview {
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
                    Picker("Background Color", selection: Binding(get: { backgroundChoice }, set: selectBackground)) {
                        ForEach(TextColorChoice.allCases) { Text($0.title).tag($0) }
                    }
                    if backgroundChoice == .custom {
                        ForEach(colorEntryFormat.fields, id: \.self) { field in
                            TextField(field == .hexadecimal ? "Background Color Hexadecimal" : field.rawValue, text: Binding(
                                get: { currentBackgroundInput.text(for: field) },
                                set: {
                                    var input = currentBackgroundInput
                                    input.edits[field] = $0
                                    customBackgroundSelected = true
                                    backgroundColorInput = input
                                    backgroundColorPending = true
                                    updatePendingInput()
                                }
                            ), prompt: Text(""))
                            .focused($backgroundColorFocus, equals: field)
                            .onSubmit { _ = commitBackgroundColor() }
                        }
                    }
                }
                numericField(.opacity)
                Picker("Blend Mode", selection: appearance.blend) {
                    ForEach(ImageAppearance.Blend.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.columns)
            .disabled(!sourceReady)
            Button("Reset Values") {
                guard commitNumericEdits() else { return }
                resetBackgroundInput()
                customBackgroundSelected = false
                context.imageDraft = ImageAppearance()
                updatePendingInput()
                if let window = context.hostWindow, window.isKeyWindow {
                    NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                        .announcement: String(localized: "Image settings reset"),
                        .priority: NSAccessibilityPriorityLevel.high.rawValue,
                    ])
                }
            }
            .disabled(!sourceReady)
            Button("Preview in Project", action: makePreview)
                .disabled(!sourceReady)
            if context.isTimelineEntry {
                Button("Update Image") { context.performUpdate() }
                    .disabled(!sourceReady || !context.canUpdate)
            }
            Picker("Video Track", selection: $context.imageTrackID) {
                ForEach(tracks) { Text($0.name).tag(Optional($0.id)) }
            }
            Button("Append") { place(.append) }.disabled(!sourceReady || context.imageTrackID == nil)
            Menu("Add at Playhead") {
                Button("Insert and Split") { place(.insert) }
                Button("Insert and Replace") { place(.replaceRemainder) }
            }.disabled(!sourceReady || context.imageTrackID == nil)
            Button("Add to Track…") { context.requestTrackPlacement(.append) }
                .disabled(!sourceReady)
        }
        .pickerStyle(.menu)
        .padding()
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Image Cutting Board")
                .editorFont(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, EditorTheme.dialogPadding)
                .padding(.vertical, 10)
                .background(EditorTheme.raisedSurface)
            ScrollView { imageControls }
                .scrollBounceBehavior(.basedOnSize)
            Divider()
            HStack {
                Spacer()
                Button { context.hostWindow?.performClose(nil) } label: {
                    Text("Close").editorFont(.body)
                }
                ContextualHelpButton(topic: .clipEditor)
            }
            .padding(.horizontal, EditorTheme.dialogPadding)
            .padding(.vertical, EditorTheme.sectionSpacing)
            .background(EditorTheme.raisedSurface)
        }
        .onChange(of: colorEntryFormat) { _, _ in resetBackgroundInput() }
        .onChange(of: appearance.wrappedValue.imageTransparent) { _, transparent in
            if transparent != false { resetBackgroundInput() }
        }
        .onChange(of: backgroundColorFocus) { previous, focused in
            if previous != nil && focused == nil && !context.closeConfirmationRequested { _ = commitBackgroundColor() }
        }
        .onChange(of: focusedField) { previous, _ in
            if let previous, !context.closeConfirmationRequested { _ = commitNumericEdit(previous) }
        }
        .onAppear { context.commitImageInput = commitImageEdits }
        .task(id: PreviewIdentity(asset: asset, appearance: context.imageDraft, size: frameSize, missing: sourceMissing)) {
            if !sourceReady {
                context.imageSourceReady = false
                readyAsset = nil
                preview = nil
                loadFailed = false
            }
            guard !sourceMissing, let asset, let source = controller.resolveURL(for: asset) else {
                context.imageSourceReady = false
                readyAsset = nil
                if !sourceMissing { loadFailed = true }
                context.cancelPendingPlacements()
                return
            }
            do {
                let image = try await StillImageRenderer.preview(source: source, settings: appearance.wrappedValue, size: frameSize)
                try Task.checkCancellation()
                let wasReady = sourceReady
                preview = NSImage(cgImage: image, size: .zero)
                readyAsset = asset
                context.imageSourceReady = true
                context.finishOpening()
                if !wasReady, context.hostWindow?.isKeyWindow == true {
                    ClipLoadingSpeech.post(ClipLoadingSpeech.announcement(
                        String(localized: "Image Ready"), completed: true))
                }
            } catch {
                guard !Task.isCancelled else { return }
                if sourceReady { report(error) }
                else {
                    loadFailed = true
                    context.cancelPendingPlacements()
                }
            }
        }
        .onDisappear {
            context.commitImageInput = nil
            context.imageSourceReady = false
        }
        .sheet(isPresented: Binding(
            get: { context.trackPlacementAction != nil },
            set: { if !$0 { context.dismissTrackPlacement() } }
        ), onDismiss: context.finishImageTrackPlacement) {
            if let action = context.trackPlacementAction {
                AddToTrackView(commandContext: context, action: action, heading: "Add to Track",
                    audioOnly: false, tracks: tracks, canCreateAudioTrack: false, canCreateVideoTrack: true,
                    addToTrack: { trackID in
                        guard context.place(action, onTrack: trackID) != nil else { return }
                        context.imageTrackID = trackID
                        context.dismissTrackPlacement()
                    },
                    createTrackAndAdd: { kind, name in
                        guard context.createTrackAndPlace(action, kind: kind, name: name) != nil else { return }
                        context.dismissTrackPlacement()
                    },
                    cancel: context.dismissTrackPlacement,
                    initialTrackID: tracks.contains { $0.id == context.imageTrackID } ? context.imageTrackID : nil)
            }
        }
        .sheet(item: $previewRequest) { request in
            ImageProjectPreview(project: request.project, urls: controller.resolvedMediaURLs(),
                                start: request.range.start, imageName: request.imageName, imageEnd: request.range.end)
        }
    }

    private var backgroundColor: ImageBackgroundColor { appearance.wrappedValue.imageBackground ?? .black }

    private var backgroundChoice: TextColorChoice {
        if customBackgroundSelected { return .custom }
        return TextColorChoice.allCases.first {
            $0 != .custom && Self.backgroundColor(from: TextGeneratorColor(choice: $0)) == backgroundColor
        } ?? .custom
    }

    private var currentBackgroundInput: CustomColorInput {
        if let backgroundColorInput, backgroundColorInput.format == colorEntryFormat { return backgroundColorInput }
        return CustomColorInput(format: colorEntryFormat, initial: SRGBColor(
            red: backgroundColor.red, green: backgroundColor.green, blue: backgroundColor.blue))
    }

    private func resetBackgroundInput() {
        backgroundColorInput = nil
        backgroundColorPending = false
        updatePendingInput()
    }

    private static func backgroundColor(from color: TextGeneratorColor) -> ImageBackgroundColor? {
        guard let (red, green, blue) = color.rgb else { return nil }
        return ImageBackgroundColor(red: red, green: green, blue: blue)
    }

    private func selectBackground(_ choice: TextColorChoice) {
        resetBackgroundInput()
        customBackgroundSelected = choice == .custom
        if choice != .custom, let color = Self.backgroundColor(from: TextGeneratorColor(choice: choice)) {
            appearance.wrappedValue.imageBackground = color
        }
    }

    private func commitBackgroundColor() -> Bool {
        guard appearance.wrappedValue.imageTransparent == false, backgroundColorPending else { return true }
        let input = currentBackgroundInput
        guard let color = input.color else {
            context.presentedError = ProjectPresentedError(title: "Invalid background color",
                message: input.invalidField?.correction ?? "Enter a valid custom color.")
            return false
        }
        appearance.wrappedValue.imageBackground = ImageBackgroundColor(red: color.red, green: color.green, blue: color.blue)
        backgroundColorPending = false
        updatePendingInput()
        return true
    }

    private func updatePendingInput() {
        context.hasPendingImageInput = !numericEdits.isEmpty || backgroundColorPending
    }

    private func commitImageEdits() -> Bool {
        commitNumericEdits() && commitBackgroundColor()
    }

    private enum NumericField: String, CaseIterable {
        case duration = "Duration in Seconds"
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
            case .duration: ""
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
        formatter.minimumFractionDigits = field == .duration ? 1 : 0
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
                    set: {
                        numericEdits[field] = $0
                        updatePendingInput()
                    }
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
        updatePendingInput()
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
        context.place(action)
    }
    private func makePreview() {
        guard sourceReady, commitImageEdits(), let asset else { return }
        do {
            let request = try ImagePreviewRequest.make(project: controller.project, source: asset,
                at: controller.timelinePlayhead, seconds: context.imageSeconds, settings: appearance.wrappedValue)
            controller.projectPlayer?.stopMixerPlayback()
            previewRequest = request
        } catch { report(error) }
    }
}

struct ImagePreviewRequest: Identifiable {
    let id = UUID()
    let project: TrimatoProject
    let range: ProjectTimeRange
    let imageName: String

    nonisolated static func make(project: TrimatoProject, source: MediaAssetRecord,
                                 at start: ProjectTime, seconds: Double, settings: ImageAppearance) throws -> Self {
        try StillImageRenderer.validate(seconds: seconds, settings: settings)
        var draft = project
        var overlay = source
        overlay.duration = ProjectTime(seconds: seconds)
        overlay.image = settings
        let range = ProjectTimeRange(start: start, duration: overlay.duration)
        let track = draft.createTrack(kind: .video, name: "Image Preview")
        let imageRange = ProjectTimeRange(start: .zero, duration: overlay.duration)
        _ = try draft.insert(asset: overlay, segments: [SourceSegment(sourceRange: imageRange)],
                             at: start, onTrack: track)
        return Self(project: draft, range: range, imageName: source.name)
    }
}

struct ImageProjectPreview: View {
    let project: TrimatoProject
    let urls: [UUID: URL]
    let start: ProjectTime
    let imageName: String
    let imageEnd: ProjectTime
    @StateObject private var player: ProjectPlayerViewModel
    @Environment(\.dismiss) private var dismiss

    init(project: TrimatoProject, urls: [UUID: URL], start: ProjectTime, imageName: String,
         imageEnd: ProjectTime? = nil, player: ProjectPlayerViewModel? = nil) {
        self.project = project
        self.urls = urls
        self.start = start
        self.imageName = imageName
        self.imageEnd = imageEnd ?? project.duration
        _player = StateObject(wrappedValue: player ?? ProjectPlayerViewModel())
    }

    var body: some View {
        CuttingBoardLayout(heading: "Image Preview", compact: false) {
            ZStack {
                VideoPlayerView(player: player.player).accessibilityHidden(true)
                if player.canControlPlayback && !player.isPlaying {
                    ImagePreviewFrame(player: player, clock: player.playbackClock, imageName: imageName,
                                      imageStart: start, imageEnd: imageEnd)
                }
            }
            .frame(width: 640, height: 280)
        } controls: {
            VStack(spacing: 10) {
                if player.isPreparing { ProgressView("Preparing Preview") }
                if let error = player.errorMessage { Text(error) }
                ImagePreviewPlayhead(player: player, clock: player.playbackClock)
                    .disabled(!player.canControlPlayback)
                    .tint(EditorTheme.playhead)
                CuttingBoardPlaybackControls(
                    enabled: player.canControlPlayback, isPlaying: player.isPlaying,
                    waitingForPreview: false, playbackRate: player.playbackRate,
                    canPlayRange: false, playsRange: .constant(false),
                    identifier: "trimato.image-preview.playback",
                    stepBackward: { player.stepBackward() }, skipBackward: player.seekBackward,
                    togglePlayback: player.togglePlayback, skipForward: player.seekForward,
                    stepForward: { player.stepForward() }, showsRangeControl: false)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
        }
        .onAppear {
            player.prepare(project: project, mediaURLs: urls, initialTime: start,
                           previewRange: ProjectTimeRange(start: start, duration: imageEnd - start))
        }
        .onDisappear {
            player.scopeKeyboardCommands(to: { false })
            player.stopMixerPlayback()
            player.cancelPreparation()
        }
    }
}

private struct ImagePreviewPlayhead: View {
    @AppStorage(AppPreferenceKey.timecodeFeedback) private var feedback = TimecodeFeedback.whenStopped
    let player: ProjectPlayerViewModel
    @ObservedObject var clock: ProjectPlaybackClock

    var body: some View {
        NativePlayheadSlider(value: Binding(get: { player.playbackFraction(at: clock.time) }, set: player.seek(toFraction:)),
            step: player.playbackFractionStep, label: "Preview playhead", identifier: "trimato.image-preview.playhead",
            spokenValue: { fraction in
                player.isPlaying ? player.spokenTimecode(at: player.time(atPlaybackFraction: fraction))
                                 : player.playheadAccessibilityValue
            }, feedback: feedback, isMoving: { player.isPlayheadMoving },
            announcesValueChanges: { player.announcesPlayheadValueChanges },
            onWindowReady: { slider in
                if let window = slider.window { player.scopeCuttingBoardKeyboardCommands(to: window) }
            })
    }
}

private struct ImagePreviewFrame: View {
    let player: ProjectPlayerViewModel
    @ObservedObject var clock: ProjectPlaybackClock
    let imageName: String
    let imageStart: ProjectTime
    let imageEnd: ProjectTime
    @State private var frame: (image: CGImage, label: String)?
    @State private var frameError: String?

    var body: some View {
        ZStack {
            if let frame {
                Image(frame.image, scale: 1, label: Text(frame.label))
                    .resizable().aspectRatio(contentMode: .fit)
                    .background(EditorTheme.workspace)
            } else if let frameError {
                Text(frameError)
            }
        }
        .task(id: clock.time) {
            guard let item = player.player.currentItem else { return }
            frameError = nil
            let generator = AVAssetImageGenerator(asset: item.asset)
            generator.videoComposition = item.videoComposition
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 540)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let frameDuration = item.videoComposition?.frameDuration ?? CMTime(value: 1, timescale: 30)
            let lastFrame = max(imageStart.cmTime, imageEnd.cmTime - frameDuration)
            let time = min(clock.time.cmTime, lastFrame)
            do {
                let result = try await withTaskCancellationHandler {
                    try await generator.image(at: time)
                } onCancel: { generator.cancelAllCGImageGeneration() }
                try Task.checkCancellation()
                let time = ProjectTime(time)
                let label = time >= imageStart && time < imageEnd ? imageName : String(localized: "Project frame")
                frame = (result.image, label)
            } catch {
                if !Task.isCancelled {
                    frame = nil
                    frameError = String(localized: "Could not show the paused frame. Move the preview playhead to try again.")
                }
            }
        }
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
