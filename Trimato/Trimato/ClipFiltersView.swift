import SwiftUI
import AVFoundation

nonisolated enum AppliedFilterSelection: Hashable, Identifiable {
    case filter(UUID)
    case voiceMatching
    case voiceSmoothing
    var id: Self { self }
}

struct ClipFiltersView: View {
    @ObservedObject var context: ClipPlacementCommandContext
    var beforePlayback: () -> Void = {}
    var focusChanged: (Bool) -> Void = { _ in }
    var scrollsEffects = true
    private typealias Focus = BoardEffectFocus<AppliedFilterSelection>
    @State private var editing: AppliedFilterSelection?
    @State private var removing: AppliedFilterSelection?
    @State private var adding = false
    @State private var pending: ClipFilter?
    @State private var pendingVoice: VoiceAdjustment?
    @State private var addition = Addition()
    @State private var origin: Focus = .add
    @FocusState private var keyboard: Focus?
    @AccessibilityFocusState private var accessibility: Focus?

    private final class Addition {
        weak var sheet: NSWindow?
        var filter: ClipFilter?
        var voice: VoiceAdjustment?
    }

    private var canAdd: Bool {
        !AddFilterChoice.available(audio: context.audioSettings != nil, existing: context.filters.map(\.kind),
            voice: context.narrationTrack == nil ? nil : context.audioSettings?.voice ?? VoiceAdjustment()).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CuttingBoardEffectsView(heading: "Clip Effects", rows: displayedFilters, canAdd: canAdd,
                keyboard: $keyboard, accessibility: $accessibility,
                add: { beforePlayback(); origin = .add; adding = true },
                edit: editFilter, toggle: toggleFilter, remove: { origin = .effect($0); removing = $0 },
                scrollsRows: scrollsEffects)
        }
        .onChange(of: keyboard) { focusChanged(keyboard != nil) }
        .onDisappear { focusChanged(false) }
        .sheet(isPresented: $adding, onDismiss: finishAddition) {
            AddClipFilterView(audio: context.audioSettings != nil, existing: context.filters.map(\.kind),
                voiceContext: context, addVoice: {
                    addition.sheet = context.hostWindow?.attachedSheet
                    addition.voice = $0
                }, beforePlayback: beforePlayback, add: {
                    addition.sheet = context.hostWindow?.attachedSheet
                    addition.filter = $0
                }, cancel: { adding = false })
        }
        .sheet(item: $removing, onDismiss: restoreFocus) { target in
            if let row = displayedFilters.first(where: { $0.id == target }) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Remove \(row.title)?").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
                    HStack {
                        Spacer()
                        Button("Cancel") { removing = nil }.keyboardShortcut(.cancelAction)
                        Button("Remove", role: .destructive) { removeFilter(target); removing = nil }
                    }
                }.padding(EditorTheme.dialogPadding).frame(width: 420)
            }
        }
        .sheet(item: $editing, onDismiss: finishEditingFilter) { request in
            switch request {
            case .filter(let id):
                if let filter = context.filters.first(where: { $0.id == id }) {
                    EditClipFilterView(filter: filter, context: context, beforePlayback: beforePlayback,
                        apply: { pending = $0; editing = nil }, cancel: { editing = nil })
                }
            case .voiceMatching, .voiceSmoothing:
                EditRecordedVoiceFilterView(context: context, smoothingOnly: request == .voiceSmoothing, beforePlayback: beforePlayback,
                    apply: { pendingVoice = $0; editing = nil }, cancel: { editing = nil })
            }
        }
    }

    private func finishAddition() {
        Task { @MainActor in
            // SwiftUI can call onDismiss before AppKit detaches the sheet.
            while let sheet = addition.sheet, sheet.sheetParent != nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if let filter = addition.filter {
                addition.filter = nil
                context.filters.append(filter)
                if !canAdd { origin = .effect(.filter(filter.id)) }
            } else if let voice = addition.voice {
                addition.voice = nil
                let matching = context.audioSettings?.voice?.targetLoudness == nil && voice.targetLoudness != nil
                context.audioSettings?.voice = voice
                if !canAdd { origin = .effect(matching ? .voiceMatching : .voiceSmoothing) }
            }
            restoreFocus()
        }
    }

    private func editFilter(_ target: AppliedFilterSelection) {
        origin = .effect(target)
        beforePlayback()
        editing = target
    }

    private func toggleFilter(_ target: AppliedFilterSelection) {
        switch target {
        case .filter(let id):
            guard let index = context.filters.firstIndex(where: { $0.id == id }) else { return }
            context.filters[index].enabled.toggle()
        case .voiceMatching:
            context.audioSettings?.voice?.matchingBypassed = context.audioSettings?.voice?.matchingBypassed != true
        case .voiceSmoothing:
            context.audioSettings?.voice?.smoothingBypassed = context.audioSettings?.voice?.smoothingBypassed != true
        }
    }

    private func removeFilter(_ target: AppliedFilterSelection) {
        let rows = displayedFilters
        guard let index = rows.firstIndex(where: { $0.id == target }) else { return }
        switch target {
        case .filter(let id): context.filters.removeAll { $0.id == id }
        case .voiceMatching:
            context.audioSettings?.voice?.targetLoudness = nil
            context.audioSettings?.voice?.matchingBypassed = nil
        case .voiceSmoothing:
            context.audioSettings?.voice?.evenOut = false
            context.audioSettings?.voice?.smoothingBypassed = nil
        }
        let remaining = displayedFilters
        origin = remaining.isEmpty ? .add : .effect(remaining[min(index, remaining.count - 1)].id)
    }

    private var displayedFilters: [BoardEffectRow<AppliedFilterSelection>] {
        var rows: [BoardEffectRow<AppliedFilterSelection>] = context.filters.map {
            BoardEffectRow(id: .filter($0.id), title: $0.kind.title, enabled: $0.enabled)
        }
        if context.audioSettings?.voice?.targetLoudness != nil {
            rows.append(BoardEffectRow(id: .voiceMatching, title: "Match voice loudness to Primary Audio", enabled: context.audioSettings?.voice?.matchingActive == true))
        }
        if context.audioSettings?.voice?.evenOut == true {
            rows.append(BoardEffectRow(id: .voiceSmoothing, title: "Even out voice", enabled: context.audioSettings?.voice?.smoothingActive == true))
        }
        return rows
    }

    private func finishEditingFilter() {
        if let pending, let index = context.filters.firstIndex(where: { $0.id == pending.id }) {
            context.filters[index] = pending
        }
        if let pendingVoice { context.audioSettings?.voice = pendingVoice }
        pending = nil
        pendingVoice = nil
        restoreFocus()
    }

    private func restoreFocus() {
        Task { @MainActor in
            await Task.yield()
            keyboard = origin
            accessibility = origin
        }
    }
}

struct EditRecordedVoiceFilterView: View {
    let context: ClipPlacementCommandContext
    let smoothingOnly: Bool
    let beforePlayback: () -> Void
    let apply: (VoiceAdjustment) -> Void
    let cancel: () -> Void
    @State private var voice: VoiceAdjustment
    @StateObject private var work = VoiceAdjustmentWork()

    init(context: ClipPlacementCommandContext, smoothingOnly: Bool, beforePlayback: @escaping () -> Void,
         apply: @escaping (VoiceAdjustment) -> Void, cancel: @escaping () -> Void) {
        self.context = context
        self.smoothingOnly = smoothingOnly
        self.beforePlayback = beforePlayback
        self.apply = apply
        self.cancel = cancel
        _voice = State(initialValue: context.audioSettings?.voice ?? VoiceAdjustment())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(smoothingOnly ? "Even out voice" : "Match voice loudness to Primary Audio").font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            if smoothingOnly {
                VoiceSmoothingControls(settings: $voice)
            } else {
                Toggle("Enable voice matching", isOn: Binding(get: { voice.matchingBypassed != true },
                    set: { voice.matchingBypassed = !$0 })).toggleStyle(.switch)
                VoiceAdjustmentControls(settings: $voice, controller: context.controller, work: work,
                    track: nil, validateTake: context.validateVoice, applyTrack: { _ in }, beforePlayback: beforePlayback)
            }
            FilterAuditionView(context: context, work: work, candidate: nil, voice: voice,
                voiceMatching: !smoothingOnly, beforePlayback: { work.cancel(); beforePlayback() })
            NativeModalActions(helpTopic: .filters, primaryTitle: "Apply", primaryEnabled: true, cancel: cancel, primary: { work.cancel(); apply(voice) })
        }
        .padding(EditorTheme.dialogPadding).frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
        .applicationMessage(work.message) { work.message = nil }
        .pendingQuitDraft(voice, pending: voice != context.audioSettings?.voice,
            validate: { try voice.validate() }, apply: {
                work.cancel()
                context.audioSettings?.voice = voice
                cancel()
            })
        .onDisappear { work.cancel() }
    }
}

nonisolated enum AddFilterChoice: Hashable, Identifiable {
    case filter(ClipFilterKind)
    case voiceMatching
    case voiceSmoothing
    var id: Self { self }
    var title: String {
        switch self {
        case .filter(let kind): kind.title
        case .voiceMatching: "Match voice loudness to Primary Audio"
        case .voiceSmoothing: "Even out voice"
        }
    }
    static func available(audio: Bool, existing: [ClipFilterKind], voice: VoiceAdjustment?) -> [Self] {
        var choices = ClipFilterKind.allCases.filter { $0.isAudio == audio && !existing.contains($0) }.map(Self.filter)
        if audio, let voice {
            if voice.targetLoudness == nil { choices.append(.voiceMatching) }
            if !voice.evenOut { choices.append(.voiceSmoothing) }
        }
        return choices
    }
}

private struct QuitFilterDraft: Equatable {
    let selection: AddFilterChoice
    let filter: ClipFilter
    let voice: VoiceAdjustment
}

struct AddClipFilterView: View {
    @Environment(\.dismiss) private var dismiss
    let available: [AddFilterChoice]
    let add: (ClipFilter) -> Void
    let cancel: () -> Void
    let voiceContext: ClipPlacementCommandContext?
    let addVoice: (VoiceAdjustment) -> Void
    let beforePlayback: () -> Void
    let initialVoice: VoiceAdjustment
    @State private var selection: AddFilterChoice
    @State private var draft: ClipFilter
    @State private var voiceDraft: VoiceAdjustment
    @StateObject private var voiceWork = VoiceAdjustmentWork()
    @FocusState private var pickerKeyboardFocused: Bool

    init(
        audio: Bool,
        existing: [ClipFilterKind],
        voiceContext: ClipPlacementCommandContext? = nil,
        addVoice: @escaping (VoiceAdjustment) -> Void = { _ in },
        beforePlayback: @escaping () -> Void = {},
        add: @escaping (ClipFilter) -> Void,
        cancel: @escaping () -> Void
    ) {
        let supportsVoice = voiceContext?.narrationTrack != nil
        var voice = voiceContext?.audioSettings?.voice ?? VoiceAdjustment()
        if voiceContext?.audioSettings?.voice == nil, let controller = voiceContext?.controller {
            if let range = controller.captionDraftRange {
                voice.referenceStart = range.start.seconds
                voice.referenceEnd = range.end.seconds
            } else { voice.referenceEnd = min(5, controller.project.duration.seconds) }
        }
        available = AddFilterChoice.available(audio: audio, existing: existing, voice: supportsVoice ? voice : nil)
        let initial = available.first ?? .filter(audio ? .tone : .brightnessContrast)
        _selection = State(initialValue: initial)
        if case .filter(let kind) = initial { _draft = State(initialValue: ClipFilter(kind: kind)) }
        else { _draft = State(initialValue: ClipFilter(kind: .tone)) }
        initialVoice = voice
        if initial == .voiceSmoothing { voice.evenOut = true; voice.smoothingBypassed = nil }
        _voiceDraft = State(initialValue: voice)
        self.voiceContext = voiceContext
        self.addVoice = addVoice
        self.beforePlayback = beforePlayback
        self.add = add
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Effect").editorFont(.title2, weight: .semibold).accessibilityAddTraits(.isHeader)
            if available.isEmpty {
                Text("All available effects have been added to this clip.")
            } else {
                Picker("Effect", selection: $selection) {
                    ForEach(available) { Text($0.title).editorFont(.body).tag($0) }
                }
                .pickerStyle(.menu)
                .focused($pickerKeyboardFocused)
                switch selection {
                case .filter:
                    ClipFilterParameters(filter: $draft)
                case .voiceMatching:
                    if let context = voiceContext {
                        VoiceAdjustmentControls(settings: $voiceDraft, controller: context.controller, work: voiceWork,
                            track: nil, validateTake: context.validateVoice, applyTrack: { _ in }, beforePlayback: beforePlayback)
                    }
                case .voiceSmoothing:
                    VoiceSmoothingControls(settings: $voiceDraft)
                }
            }
            if let context = voiceContext, !available.isEmpty {
                FilterAuditionView(context: context, work: voiceWork,
                    candidate: { if case .filter = selection { return draft }; return nil }(),
                    voice: selection == .voiceMatching || selection == .voiceSmoothing ? voiceDraft : nil,
                    voiceMatching: selection == .voiceMatching,
                    beforePlayback: { voiceWork.cancel(); beforePlayback() })
                }
            NativeModalActions(helpTopic: .filters,
                primaryTitle: "Add",
                primaryEnabled: !available.isEmpty &&
                    (selection != .voiceMatching || voiceDraft.targetLoudness != nil) &&
                    (selection != .voiceSmoothing || voiceDraft.evenOut),
                cancel: cancel,
                primary: {
                    voiceWork.cancel()
                    if case .filter = selection { add(draft) }
                    else { addVoice(voiceDraft) }
                    dismiss()
                }
            )
        }
        .padding(EditorTheme.dialogPadding)
        .frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
        .applicationMessage(voiceWork.message) { voiceWork.message = nil }
        .pendingQuitDraft(QuitFilterDraft(selection: selection, filter: draft, voice: voiceDraft), pending: !available.isEmpty,
            validate: {
                if selection == .voiceMatching && voiceDraft.targetLoudness == nil {
                    throw QuitDraftError(message: "Match the voice to Primary Audio before saving this filter.")
                }
                if selection == .voiceMatching || selection == .voiceSmoothing { try voiceDraft.validate() }
            }, apply: {
                guard let context = voiceContext else { throw QuitDraftError(message: "The filter's clip is no longer open.") }
                voiceWork.cancel()
                if case .filter = selection {
                    context.filters.removeAll { $0.id == draft.id }
                    context.filters.append(draft)
                } else { context.audioSettings?.voice = voiceDraft }
                cancel()
            })
        .task {
            await Task.yield()
            guard !available.isEmpty else { return }
            pickerKeyboardFocused = true
        }
        .onChange(of: selection) { _, choice in
            voiceWork.cancel()
            if case .filter(let kind) = choice { draft = ClipFilter(kind: kind) }
            if choice == .voiceMatching || choice == .voiceSmoothing { voiceDraft = initialVoice }
            if choice == .voiceSmoothing { voiceDraft.evenOut = true; voiceDraft.smoothingBypassed = nil }
        }
        .onDisappear { voiceWork.cancel() }
    }
}

struct EditClipFilterView: View {
    @State var filter: ClipFilter
    @StateObject private var previewWork = VoiceAdjustmentWork()
    var context: ClipPlacementCommandContext? = nil
    var beforePlayback: () -> Void = {}
    let apply: (ClipFilter) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(filter.kind.title).font(EditorTheme.dialogTitle).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Enable \(filter.kind.title)", isOn: $filter.enabled)
                ClipFilterParameters(filter: $filter)
            }
            if let context {
                FilterAuditionView(context: context, work: previewWork, candidate: filter, voice: nil,
                    voiceMatching: false, beforePlayback: beforePlayback)
            }
            Button("Reset \(filter.kind.title)") {
                let id = filter.id
                let enabled = filter.enabled
                let postProcessing = filter.isPostProcessingEqualizer
                filter = ClipFilter(kind: filter.kind)
                filter.isPostProcessingEqualizer = postProcessing
                filter.id = id
                filter.enabled = enabled
            }

            NativeModalActions(helpTopic: .filters,
                primaryTitle: "Apply",
                primaryEnabled: true,
                cancel: cancel,
                primary: { previewWork.cancel(); apply(filter) }
            )
        }.padding(EditorTheme.dialogPadding).frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
        .applicationMessage(previewWork.message) { previewWork.message = nil }
        .pendingQuitDraft(filter, pending: context?.filters.first(where: { $0.id == filter.id }) != filter, apply: {
            guard let context, let index = context.filters.firstIndex(where: { $0.id == filter.id }) else {
                throw QuitDraftError(message: "The filter's clip is no longer open.")
            }
            previewWork.cancel()
            context.filters[index] = filter
            cancel()
        })
        .onDisappear { previewWork.cancel() }
    }
}

/// Shared native controls for audio and video, in both Add and Edit Filter.
struct ClipFilterParameters: View {
    @Binding var filter: ClipFilter

    var body: some View {
        if filter.kind == .tone {
            Menu("EQ presets") {
                ForEach(EqualizerPreset.allCases, id: \.self) { preset in
                    Button(preset.rawValue) {
                        var audio = filter.toneSettings
                        preset.apply(to: &audio)
                        filter.values["low"] = audio.lowGainDecibels
                        filter.values["mid"] = audio.midGainDecibels
                        filter.values["high"] = audio.highGainDecibels
                    }
                }
            }
        }
        if filter.kind == .reverb {
            Menu("Room: \(["Small room", "Medium room", "Large room"][min(max(Int(filter.value("room")), 0), 2)])") {
                ForEach(Array(["Small room", "Medium room", "Large room"].enumerated()), id: \.offset) { index, name in
                    Button(name) { filter.values["room"] = Double(index) }
                }
            }
        }
        if filter.kind == .backgroundNoise {
            Toggle("Detect background noise level automatically", isOn: Binding(
                get: { filter.detectsNoiseAutomatically },
                set: { filter.automaticNoiseDetection = $0 }))
        }
        ForEach(filter.kind.parameters.filter { parameter in
            parameter.id != "room" && (parameter.id != "highpass" || filter.highPassEnabled) && (parameter.id != "lowpass" || filter.lowPassEnabled)
                && (parameter.id != "noiseFloor" || !filter.detectsNoiseAutomatically)
        }) { parameter in
            if filter.kind.isAudio {
				AudioValueSlider(label: parameter.id == "length" ? "Reverb length" : parameter.label, value: valueBinding(parameter), range: parameter.range,
                    step: parameter.step, unit: unit(parameter), identifier: "trimato.filter.\(parameter.id)")
            } else if filter.kind == .technicolor, parameter.id != "amount" {
                Picker(parameter.label, selection: valueBinding(parameter, snap: true)) {
                    ForEach(-20...20, id: \.self) { offset in
                        Text(FilmLook.offsetDescription(Double(offset))).tag(Double(offset))
                    }
                }
                .pickerStyle(.menu)
            } else {
				let pixels = filter.kind == .cropOrientation
				let percent = filter.kind == .technicolor || filter.kind == .bleachBypass
				ValueAdjustment(label: pixels ? parameter.label.replacingOccurrences(of: " in Pixels", with: "") : parameter.label,
					value: valueBinding(parameter), range: parameter.range, step: parameter.step,
					unit: pixels ? " px" : percent ? "%" : "",
					identifier: "trimato.filter.\(parameter.id)", digits: pixels ? 0 : 6)
            }
        }
        if filter.kind == .tone {
            Toggle("Reduce low rumble", isOn: $filter.highPassEnabled)
            Toggle("Reduce high-frequency hiss", isOn: $filter.lowPassEnabled)
        }
        if filter.kind == .cropOrientation {
            Picker("Rotation Clockwise", selection: $filter.rotation) {
                ForEach([0, 90, 180, 270], id: \.self) { Text("\($0) degrees").tag($0) }
            }
            .pickerStyle(.menu)
            Toggle("Flip Horizontally", isOn: $filter.flipHorizontal)
            Toggle("Flip Vertically", isOn: $filter.flipVertical)
        }
    }

    private func unit(_ parameter: FilterParameter) -> String {
        if filter.kind == .vocalIsolation { return "percent" }
		if parameter.id == "delay" { return "milliseconds" }
        if filter.kind == .plateReverb { return parameter.id == "length" ? "seconds" : "percent" }
        if ["highpass", "lowpass"].contains(parameter.id) { return "Hz" }
        if parameter.id == "target" { return "LUFS" }
        if parameter.id == "ratio" { return "" }
        if parameter.id == "amount", [.reverb, .softenS, .echo].contains(filter.kind) { return "percent" }
        return "dB"
    }

    private func valueBinding(_ parameter: FilterParameter, snap: Bool = false) -> Binding<Double> {
        Binding(get: { filter.value(parameter.id) }, set: { value in
            guard value.isFinite else { return }
            let adjusted = snap ? (value / parameter.step).rounded() * parameter.step : value
            filter.values[parameter.id] = min(max(adjusted, parameter.range.lowerBound), parameter.range.upperBound)
        })
    }
}

/// Auditions a copy of the editor draft. No project or editor settings are published.
struct FilterAuditionView: View {
    let context: ClipPlacementCommandContext
    @ObservedObject var work: VoiceAdjustmentWork
    let candidate: ClipFilter?
    let voice: VoiceAdjustment?
    let voiceMatching: Bool
    let beforePlayback: () -> Void
    @State private var comparison = ""
    @State private var bypass = false
    @State private var withShow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Preview").editorFont(.headline).accessibilityAddTraits(.isHeader)
            if context.audioSettings == nil {
                VideoPlayerView(player: work.player).frame(height: 160)
            }
            Toggle("Bypass filter", isOn: $bypass).toggleStyle(.switch)
            if context.isTimelineEntry && context.audioSettings != nil {
                Toggle("Play with Primary Audio", isOn: $withShow).toggleStyle(.switch)
            }
            Button {
                if work.busy || work.playing { work.cancel() }
                else { play(enabled: !bypass, mixed: withShow) }
            } label: {
                Text(work.busy || work.playing ? "Stop preview" : "Play preview").editorFont(.body)
            }
            .disabled(!bypass && voiceMatching && voice?.targetLoudness == nil && !work.busy && !work.playing)
            if work.busy { Text("Preparing preview…") }
            Text(comparison)
        }
        .onChange(of: candidate) { updatePreview() }
        .onChange(of: voice) { updatePreview() }
        .onChange(of: bypass) { updatePreview() }
        .onChange(of: withShow) { updatePreview() }
        .onDisappear { work.cancel() }
    }

    func settings(enabled: Bool) -> ([ClipFilter], AudioClipSettings?) {
        var filters = context.filters
        var audio = context.audioSettings
        if var candidate {
            candidate.enabled = enabled
            if let index = filters.firstIndex(where: { $0.id == candidate.id }) {
                if enabled { filters[index] = candidate }
                else { filters.remove(at: index) }
            } else {
                filters.removeAll { $0.kind == candidate.kind && $0.isPostProcessingEqualizer == candidate.isPostProcessingEqualizer }
                if enabled { filters.append(candidate) }
            }
        }
        if var voice {
            if voiceMatching { voice.matchingBypassed = !enabled }
            else { voice.smoothingBypassed = !enabled }
            audio?.voice = voice
        }
        return (filters, audio)
    }

    private func updatePreview() {
        comparison = ""
        let position = max(0, work.player.currentTime().seconds)
        if work.playing { play(enabled: !bypass, mixed: withShow, position: position) }
        else { work.cancel() }
    }

    private func play(enabled: Bool, mixed: Bool, position: Double = 0) {
        beforePlayback()
        let (filters, audio) = settings(enabled: enabled)
        work.run(soundFeedback: true) {
            if mixed {
                let url = try await context.voiceMixedPreview(filters: filters, audio: audio)
                do { try await work.play(url, position: position) }
                catch { try? FileManager.default.removeItem(at: url); throw error }
                return
            }
            guard let asset = context.controller.asset(for: context.editSelection),
                  let source = context.controller.resolveURL(for: asset) else {
                throw AudioCaptureError.message("Relink this clip before previewing its filters.")
            }
            let url = try await ClipFilterRenderer.render(source: source, filters: filters,
                audio: audio != nil, duration: asset.duration.seconds, segments: context.segments, audioSettings: audio)
            do {
                if audio != nil {
                    if voiceMatching, enabled, let target = voice?.targetLoudness {
                        var unMatched = audio
                        unMatched?.voice?.targetLoudness = nil
                        let baseline = try await ClipFilterRenderer.render(source: source, filters: filters,
                            audio: true, duration: asset.duration.seconds, segments: context.segments, audioSettings: unMatched)
                        defer { try? FileManager.default.removeItem(at: baseline) }
                        let before = try await VoiceAudioProcessor.measure(baseline)
                        let after = try await VoiceAudioProcessor.measure(url)
                        comparison = String(format: "Loudness change: %+.1f dB. Primary Audio reference: %.1f LUFS.", after - before, target)
                    }
                    try await work.play(url, position: position)
                } else {
                    if try await SpatialAudioPlan.detect(in: AVURLAsset(url: url)) {
                        try await work.play(url, position: position)
                        return
                    }
                    let edited = try await EditedCompositionBuilder.build(asset: AVURLAsset(url: source),
                        sourceRanges: context.segments.map { CMTimeRange(start: $0.sourceRange.start.cmTime, duration: $0.duration.cmTime) })
                    for track in try await edited.loadTracks(withMediaType: .video) { edited.removeTrack(track) }
                    let filtered = AVURLAsset(url: url)
                    if let track = try await filtered.loadTracks(withMediaType: .video).first,
                       let destination = edited.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try destination.insertTimeRange(CMTimeRange(start: .zero, duration: try await filtered.load(.duration)), of: track, at: .zero)
                        destination.preferredTransform = try await track.load(.preferredTransform)
                    }
                    try await work.play(url, asset: edited, position: position)
                }
            } catch { try? FileManager.default.removeItem(at: url); throw error }
        }
    }
}
