import AppKit
import Combine
import AVFoundation
import SwiftUI

struct ContentView: View {
    @Environment(\.undoManager) private var undoManager
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    @ObservedObject private var viewModel: VideoPlayerViewModel
    private let editorHeading: String?
    private let compact: Bool
    private let portraitPreview: Bool
    private let compactAudio: Bool
    private let isPreparingSource: Bool
    private let isPreparingClipPreview: Bool
    private let entryCompleted: () -> Void
    enum JumpFocus: Hashable { case timecode, playhead }
    @State private var jumpInput: JumpToTimeInput?
    @State private var jumpCompleted = false
    @FocusState private var jumpKeyboardFocus: JumpFocus?
    @AccessibilityFocusState private var jumpAccessibilityFocus: JumpFocus?
    @State private var showingSilenceTrim = false
	private enum VideoPreviewFocus: Hashable { case videoFrame }
	@AccessibilityFocusState(for: .voiceOver) private var videoPreviewFocus: VideoPreviewFocus?
	@State private var captionSecond = 0
    @StateObject private var entryFocus = ClipEditorEntryFocus()

    init(
        viewModel: VideoPlayerViewModel,
        editorHeading: String? = nil,
        compact: Bool = false,
        portraitPreview: Bool = false,
        compactAudio: Bool = false,
        isPreparingSource: Bool = false,
        isPreparingClipPreview: Bool = false,
        entryCompleted: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.editorHeading = editorHeading
        self.compact = compact
        self.portraitPreview = portraitPreview
        self.compactAudio = compactAudio
        self.isPreparingSource = isPreparingSource
        self.isPreparingClipPreview = isPreparingClipPreview
        self.entryCompleted = entryCompleted
    }

    var body: some View {
        CuttingBoardLayout(heading: editorHeading, compact: compact,
                           portraitPreview: portraitPreview && viewModel.hasVideo, fitsStandaloneControls: !compact) {
            videoArea
        } controls: {
            controlsArea
        }
        .editorAppearance()
        .focusedObject(viewModel)
        .toolbar {
            ToolbarItemGroup {
                Button { viewModel.goToStart() } label: {
                    Label("Go to start", systemImage: "backward.end.fill")
                }
                .help("Go to start")
                .disabled(!canNavigateTimeline)

                Button { viewModel.goToPreviousTimelinePoint() } label: {
                    Label("Previous timeline point", systemImage: "chevron.left.2")
                }
                .help("Previous timeline point")
                .disabled(!canNavigateTimeline)

                Button { viewModel.goToNextTimelinePoint() } label: {
                    Label("Next timeline point", systemImage: "chevron.right.2")
                }
                .help("Next timeline point")
                .disabled(!canNavigateTimeline)

                Button { viewModel.goToEnd() } label: {
                    Label("Go to end", systemImage: "forward.end.fill")
                }
                .help("Go to end")
                .disabled(!canNavigateTimeline)
            }
        }
        .sheet(item: $jumpInput, onDismiss: {
            let target: JumpFocus = jumpCompleted ? .playhead : .timecode
            Task { @MainActor in
                await Task.yield()
                ClipEntryDiagnostics.record("jump.clip.return target=\(target)")
                // Native keyboard focus performs the handoff. A second accessibility
                // focus write reports a window update (see the Editor pane handoff).
                jumpKeyboardFocus = target
            }
        }) { input in
            JumpToTimeView(input: input, cancel: { jumpInput = nil }, seek: viewModel.jump) {
                jumpCompleted = true
                jumpInput = nil
            }
        }
        .modifier(TrimPauseWindow(presented: $showingSilenceTrim, boardWindow: { entryFocus.window }) { applied in
            TrimSilencesView(viewModel: viewModel, undoManager: entryFocus.window?.undoManager ?? undoManager,
                             applied: applied)
        })
        .modifier(ClipCaptionImporter(captions: viewModel.captions, owner: { entryFocus.window }))
		.sheet(item: $viewModel.editPointInput) { input in
            ClipEditPointView(input: input) { timeline in
                try await viewModel.applyEditPoint(input, timeline: timeline, undoManager: undoManager)
            }
        }
        .applicationMessage(viewModel.exportErrorMessage.map {
            ApplicationMessageDescriptor(title: viewModel.exportFailureTitle, message: $0)
        }) {
            viewModel.dismissExportError()
        }
        .onDisappear {
            viewModel.closeMedia()
        }
    }

    private var entryFocusReady: Bool {
        viewModel.hasMedia && viewModel.duration > 0 && !isPreparingSource &&
            !viewModel.isLoadingMedia && !isPreparingClipPreview
    }

    // MARK: - Video area

    private var canNavigateTimeline: Bool {
        viewModel.hasMedia && !viewModel.isExporting && !viewModel.isApplyingEdit
    }

	@ViewBuilder
	private var videoArea: some View {
		if compactAudio && !viewModel.showsAudioWaveforms {
			EmptyView()
		} else if viewModel.hasMedia && viewModel.hasVideo {
			EditorVideoPreview(
				player: viewModel.player,
				captionCues: ClipCaptionSession.preview(viewModel.visibleCaptions, second: captionSecond),
				captionDuration: ProjectTime(seconds: viewModel.duration),
				captionRenderSize: ClipCaptionSession.previewSize(viewModel.player.currentItem?.presentationSize),
				accessibleFrame: true,
				frameDescription: viewModel.accessibilityTimecodeLabel,
				frameIdentifier: "trimato.cutting-board.frame",
				minimumHeight: portraitPreview ? 180 : 96,
				focus: $videoPreviewFocus,
				focusTarget: .videoFrame
			) {
				EmptyView()
			}
			.onReceive(viewModel.playbackClock.$time.map { Int($0) }.removeDuplicates()) {
				if !viewModel.visibleCaptions.isEmpty { captionSecond = $0 }
			}
			.onChange(of: viewModel.visibleCaptions) { captionSecond = Int(viewModel.currentTime) }
		} else {
			nonVideoArea
		}
	}

	private var nonVideoArea: some View {
		ZStack {
			EditorTheme.workspace
			if viewModel.hasMedia {
				if viewModel.showsAudioWaveforms {
					AudioWaveformView(samples: viewModel.waveformSamples, isLoading: viewModel.isPreparingWaveform)
				}
			} else if !viewModel.isLoadingMedia {
				VStack(spacing: 16) {
					Image(systemName: "waveform")
						.font(.system(size: 64))
						.foregroundStyle(EditorTheme.secondaryText)
					Text(viewModel.mediaStatus ?? "Open an audio or video file to begin")
						.foregroundStyle(EditorTheme.secondaryText)
				}
			}
		}
		.frame(minWidth: 640, minHeight: compactAudio ? 64 : compact ? 120 : 96,
		       maxHeight: compactAudio ? 88 : compact ? 240 : .infinity)
		.overlay(alignment: .bottom) {
			Rectangle()
				.fill(EditorTheme.separator)
				.frame(height: 1)
				.accessibilityHidden(true)
		}
	}

    // MARK: - Controls

	@AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard

	private var playbackAndTrim: some View {
		VStack(spacing: 10) {
			playbackControls
			Button { showingSilenceTrim = true } label: { Text("Trim Silences…").editorFont(.body) }
				.disabled(!viewModel.canTrimSilences)
		}
	}

	private static func playbackWidth(_ textSize: InterfaceTextSize) -> CGFloat {
		max(316, EditorControlLayout.playbackWidth(textSize: textSize))
	}

	static func standaloneWidth(_ player: VideoPlayerViewModel, textSize: InterfaceTextSize) -> CGFloat {
		let markers = EditorControlLayout.markerRowWidth(inValue: player.inMarkerDisplay,
			outValue: player.outMarkerDisplay, textSize: textSize)
		return max(700, 40 + playbackWidth(textSize) + EditorTheme.sectionSpacing + markers)
	}

	@ViewBuilder private var details: some View {
		if compact {
			playbackAndTrim
		} else {
			HStack(alignment: .top, spacing: EditorTheme.sectionSpacing) {
				playbackAndTrim.frame(width: Self.playbackWidth(textSize))
				ClipMarkerControlsView(viewModel: viewModel)
			}
		}
	}

	private var controlsArea: some View {
        VStack(spacing: 10) {
            ClipLivePlayhead(clock: viewModel.playbackClock, duration: viewModel.duration,
                step: viewModel.playbackFractionStep,
                spokenValue: { fraction in
                    viewModel.spokenTime(CMTime(seconds: fraction * viewModel.duration, preferredTimescale: 600_000))
                }, isMoving: { viewModel.isPlayheadMoving }, seek: viewModel.seek,
                entry: ClipEditorEntryRequest(owner: entryFocus, ready: entryFocusReady,
					willEnter: viewModel.refreshAccessibilityValueForFocus, completed: entryCompleted),
                keyboardFocus: $jumpKeyboardFocus, accessibilityFocus: $jumpAccessibilityFocus)
            .disabled(viewModel.duration <= 0)
            .tint(EditorTheme.playhead)

            clipTimecode
			details
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(EditorTheme.controlSurface)
    }

    private var clipTimecode: some View {
        Button {
            jumpCompleted = false
            jumpInput = viewModel.prepareJumpToTime()
        } label: {
            VStack(spacing: 2) {
                ClipLiveTimecode(clock: viewModel.playbackClock, showingFrames: viewModel.showingFrames)
                    .editorFont(.title1, design: .monospaced, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(EditorTheme.accent(for: accentChoice))
                Text(viewModel.showingFrames ? "Frames" : "Timecode")
                    .editorFont(.caption1, design: .monospaced)
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.hasMedia)
        .accessibilityLabel("Clip timecode")
        .accessibilityValue(viewModel.accessibilityTimecodeLabel)
        .focused($jumpKeyboardFocus, equals: .timecode)
        .accessibilityFocused($jumpAccessibilityFocus, equals: .timecode)
    }

    private var playbackControls: some View {
        CuttingBoardPlaybackControls(
            enabled: viewModel.hasMedia && !viewModel.isExporting && !viewModel.isApplyingEdit,
            isPlaying: viewModel.isPlaying, waitingForPreview: viewModel.waitingForClipPreview,
            playbackRate: Float(viewModel.playbackRate),
            canPlayRange: viewModel.canPlayInOutRange && canNavigateTimeline,
            playsRange: Binding(get: { viewModel.playsInOutRange }, set: viewModel.setPlaysInOutRange),
            identifier: "trimato.clip-editor.playback",
            stepBackward: viewModel.stepBackward, skipBackward: viewModel.seekBackward,
            togglePlayback: viewModel.togglePlayPause, skipForward: viewModel.seekForward,
            stepForward: viewModel.stepForward)
    }

}

struct ClipExportControlsView: View {
    @ObservedObject var viewModel: VideoPlayerViewModel
    var leadingAligned = false

    var body: some View {
		let actions = leadingAligned ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
			: AnyLayout(HStackLayout(spacing: EditorTheme.actionSpacing))
		return VStack(alignment: leadingAligned ? .leading : .center, spacing: 6) {
			actions {
				exportButtons
			}
			if !viewModel.isExporting, let exportStatus = viewModel.exportStatus {
				Text(exportStatus)
					.editorFont(.caption1)
					.foregroundStyle(EditorTheme.secondaryText)
			}
		}
		.frame(maxWidth: .infinity, alignment: leadingAligned ? .leading : .center)
	}

	@ViewBuilder private var exportButtons: some View {
		Button {
			viewModel.exportTrimmedClip()
		} label: {
			Text("Export Clip\u{2026}").editorFont(.body)
		}
		.buttonStyle(.borderedProminent)
		.editorPrimaryAction()
		.disabled(!viewModel.canExport)

		if viewModel.showsWaveformExport {
			Button(action: viewModel.exportWaveformImage) {
				Text("Export Waveform Image\u{2026}").editorFont(.body)
			}
			.disabled(!viewModel.canExportWaveform)
		}
	}
}

struct ClipMarkerControlsView: View {
    @ObservedObject var viewModel: VideoPlayerViewModel

    var body: some View {
        CuttingBoardMarkerControls(inDisplay: viewModel.inMarkerDisplay, outDisplay: viewModel.outMarkerDisplay,
            hasIn: viewModel.inMarker != nil, hasOut: viewModel.outMarker != nil,
            enabled: viewModel.hasMedia && !viewModel.isExporting && !viewModel.isApplyingEdit,
            identifier: "trimato.clip-editor.markers", markIn: viewModel.markIn, markOut: viewModel.markOut,
            clearIn: viewModel.clearIn, clearOut: viewModel.clearOut) {
                Button(action: viewModel.deleteSelection) { Text("Delete Selection").editorFont(.body) }
                    .fixedSize().disabled(!viewModel.canDeleteSelection)
            }
    }

}

/// Entry focus is a single pending request. Sheets may delay it, but dismissing
/// later dialogs must not create a new request while the user is editing.
nonisolated struct ClipEditorEntryFocusPolicy {
    private(set) var pending = true

    mutating func consume(ready: Bool, isKeyWindow: Bool, hasSheet: Bool) -> Bool {
        guard pending, ready, isKeyWindow, !hasSheet else { return false }
        pending = false
        return true
    }
}

@MainActor
struct ClipEditorEntryRequest {
    let owner: ClipEditorEntryFocus
    let ready: Bool
    let willEnter: () -> Void
    let completed: () -> Void
}

@MainActor
final class ClipEditorEntryFocus: ObservableObject {
    private var policy = ClipEditorEntryFocusPolicy()
    private(set) weak var window: NSWindow?
    private weak var slider: NativePlayheadSlider.PlayheadSlider?
    private var ready = false
    private var willEnter: (() -> Void)?
    private var completed: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var delivery: Task<Void, Never>?
    private var windowIsClosing = false
    private let isWindowAvailable: @MainActor (NSWindow) -> Bool

	init(isWindowAvailable: @escaping @MainActor (NSWindow) -> Bool = {
        $0.isKeyWindow && NSApp?.isActive == true && NSApp?.modalWindow == nil
    }) {
        self.isWindowAvailable = isWindowAvailable
    }

    func update(_ request: ClipEditorEntryRequest, slider: NativePlayheadSlider.PlayheadSlider) {
		guard !windowIsClosing else { return }
        if ready != request.ready {
            ClipEntryDiagnostics.record("entry.ready=\(request.ready)")
        }
        ready = request.ready
		self.slider = slider
        willEnter = request.willEnter
        completed = request.completed
        schedule()
    }

    func attach(_ window: NSWindow?, slider: NativePlayheadSlider.PlayheadSlider) {
        guard self.slider === slider else { return }
        guard !windowIsClosing else { return }
        guard self.window !== window else { return }
        cancelDelivery()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        ClipEntryDiagnostics.record("entry.attach \(ClipEntryDiagnostics.window(window))")
        self.window = window
        guard let window else { return }
        observe(NSWindow.willCloseNotification, object: window) {
            $0.windowIsClosing = true
            $0.detachFromWindow()
            $0.slider = nil
            $0.willEnter = nil
            $0.completed = nil
        }
		observe(NSWindow.didBecomeKeyNotification, object: window) {
			$0.labelNavigationToolbar()
			$0.schedule()
		}
		Task { @MainActor [weak self] in self?.labelNavigationToolbar() }
        observe(NSWindow.willBeginSheetNotification, object: window) { $0.cancelDelivery() }
        observe(NSWindow.didEndSheetNotification, object: window) { $0.schedule() }
        observe(NSApplication.didBecomeActiveNotification, object: nil) { $0.schedule() }
        schedule()
    }

	private func labelNavigationToolbar() {
		guard let window, window.toolbar != nil, let frame = window.contentView?.superview else { return }
		func toolbar(in view: NSView) -> NSView? {
			if view.accessibilityRole() == .toolbar { return view }
			for child in view.subviews {
				if let found = toolbar(in: child) { return found }
			}
			return nil
		}
		toolbar(in: frame)?.setAccessibilityLabel("Clip Navigation")
	}

	private func observe(_ name: Notification.Name, object: AnyObject?,
                         action: @escaping @MainActor (ClipEditorEntryFocus) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    private func schedule() {
        guard policy.pending, delivery == nil else { return }
        delivery = Task { @MainActor [weak self] in
            // Run outside the representable update and native window callbacks.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.delivery = nil
            guard self.policy.pending, self.ready,
                  let slider = self.slider, let window = self.window,
                  slider.window === window, self.isWindowAvailable(window),
				window.attachedSheet == nil, slider.isEnabled, slider.acceptsFirstResponder else { return }
            ClipEntryDiagnostics.record("entry.willEnter \(ClipEntryDiagnostics.window(window))")
            self.willEnter?()
            if window.firstResponder !== slider {
                ClipEntryDiagnostics.record("entry.requestFocus target=\(ClipEntryDiagnostics.identity(slider)) \(ClipEntryDiagnostics.window(window))")
                guard window.makeFirstResponder(slider) else {
                    ClipEntryDiagnostics.record("entry.requestRejected")
                    return
                }
            }
            // AppKit can report success while choosing the window instead of the requested view.
            guard window.firstResponder === slider,
                  self.policy.consume(ready: self.ready, isKeyWindow: true, hasSheet: false) else { return }
            ClipEntryDiagnostics.record("entry.completed \(ClipEntryDiagnostics.window(window))")
            ClipEntryDiagnostics.snapshot(slider)
            self.completed?()
        }
    }

    private func cancelDelivery() {
        delivery?.cancel()
        delivery = nil
    }

    func disconnect(slider: NativePlayheadSlider.PlayheadSlider) {
        guard self.slider === slider else { return }
        detachFromWindow()
        self.slider = nil
        willEnter = nil
        completed = nil
    }

    func detachFromWindow(slider: NativePlayheadSlider.PlayheadSlider) {
        guard self.slider === slider else { return }
        detachFromWindow()
    }

    private func detachFromWindow() {
        cancelDelivery()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        window = nil
    }
}

private struct ClipLiveTimecode: View {
    @AppStorage(AppPreferenceKey.timecodeStyle) private var storedStyle = ""
    @AppStorage(AppPreferenceKey.precisionTimecode) private var precisionTimecode = true
    @ObservedObject var clock: ClipPlaybackClock
    let showingFrames: Bool
    var body: some View {
        Text(AppPreferences.displayTimecode(seconds: clock.time, frame: clock.frame, milliseconds: precisionTimecode,
            style: showingFrames ? .frames : (TimecodeStyle(rawValue: storedStyle) ?? AppPreferences.timecodeStyle)))
    }
}

private struct ClipLivePlayhead: View {
    @AppStorage(AppPreferenceKey.timecodeFeedback) private var feedback = TimecodeFeedback.whenStopped
    @ObservedObject var clock: ClipPlaybackClock
    let duration: Double
    let step: Double
    let spokenValue: (Double) -> String
    let isMoving: () -> Bool
    let seek: (Double) -> Void
    let entry: ClipEditorEntryRequest
    var keyboardFocus: FocusState<ContentView.JumpFocus?>.Binding
    var accessibilityFocus: AccessibilityFocusState<ContentView.JumpFocus?>.Binding
    var body: some View {
        NativePlayheadSlider(value: Binding(get: { duration > 0 ? clock.time / duration : 0 }, set: seek),
            step: step, label: "Clip playhead", identifier: ClipEditorAccessibilityIdentifier.playhead,
            spokenValue: spokenValue, feedback: feedback, isMoving: isMoving, clipEntry: entry)
            .focused(keyboardFocus, equals: .playhead)
            .accessibilityFocused(accessibilityFocus, equals: .playhead)
    }
}
