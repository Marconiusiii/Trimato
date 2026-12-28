import SwiftUI

// Both clip and track editors use this fixed preview/control hierarchy.
struct CuttingBoardLayout<Preview: View, Controls: View>: View {
    let heading: String?
    let compact: Bool
    var portraitPreview = false
	var fitsStandaloneControls = false
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let controls: () -> Controls
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @State private var availableWidth: CGFloat = 0

    private var controlsWidth: CGFloat { max(400, 220 * textSize.scale) }
    private var sideBySide: Bool { portraitPreview && availableWidth >= controlsWidth + 240 }

    var body: some View {
        VStack(spacing: 0) {
            if let heading {
                Text(heading)
                    .editorFont(.title2, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(EditorTheme.raisedSurface)
                Divider()
            }
            let layout = sideBySide ? AnyLayout(HStackLayout(alignment: .top))
                : AnyLayout(VStackLayout(spacing: 0))
            layout {
                preview()
                controls()
                    .frame(width: sideBySide ? controlsWidth : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minWidth: 640, minHeight: fitsStandaloneControls ? nil : (compact ? 280 : 480))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(EditorTheme.workspace)
    }
}

struct CuttingBoardPlaybackControls: View {
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    let enabled: Bool
    let isPlaying: Bool
    let waitingForPreview: Bool
    let playbackRate: Float
    let canPlayRange: Bool
    @Binding var playsRange: Bool
    let identifier: String
    let stepBackward: () -> Void
    let skipBackward: () -> Void
    let togglePlayback: () -> Void
    let skipForward: () -> Void
    let stepForward: () -> Void
    var showsRangeControl = true

    var body: some View {
        GroupBox {
            VStack(spacing: 8) {
                speedBadge

                HStack(spacing: EditorTheme.actionSpacing) {
                    Button { stepBackward() } label: {
                        Image(systemName: "backward.frame.fill").font(.system(size: 17, weight: .medium)).frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!enabled)
                    .accessibilityLabel("Step backward one frame")

                    Button { skipBackward() } label: {
                        Image(systemName: "gobackward.10").font(.system(size: 17, weight: .medium)).frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!enabled)
                    .accessibilityLabel("Skip back 10 seconds")

                    Button { togglePlayback() } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .frame(width: 32, height: 24)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EditorTheme.controlAccent(for: accentChoice))
                    .disabled(!enabled)
                    .accessibilityLabel(waitingForPreview ? "Cancel pending playback" : isPlaying ? "Pause" : "Play")

                    Button { skipForward() } label: {
                        Image(systemName: "goforward.10").font(.system(size: 17, weight: .medium)).frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!enabled)
                    .accessibilityLabel("Skip forward 10 seconds")

                    Button { stepForward() } label: {
                        Image(systemName: "forward.frame.fill").font(.system(size: 17, weight: .medium)).frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!enabled)
                    .accessibilityLabel("Step forward one frame")
                }
                .tint(EditorTheme.accent(for: accentChoice))
                .disabled(!enabled)
                .padding(.bottom, 8)
                if showsRangeControl {
                    Toggle("Play In–Out Range", isOn: $playsRange)
                        .toggleStyle(.checkbox)
                        .disabled(!canPlayRange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 4)
        } label: {
            Text("Playback").editorFont(.headline).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback")
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private var speedBadge: some View {
        if isPlaying, playbackRate != 1.0 {
            Text(playbackRate < 0
                 ? "← \(Int(abs(playbackRate)))×"
                 : "\(Int(playbackRate))× →")
                .editorFont(.caption1, design: .monospaced, weight: .medium)
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(EditorTheme.raisedSurface, in: Capsule())
                .accessibilityHidden(true)
        }
    }
}

struct CuttingBoardMarkerControls<AdditionalControls: View>: View {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    let inDisplay: String
    let outDisplay: String
    let hasIn: Bool
    let hasOut: Bool
    let enabled: Bool
    let identifier: String
    let markIn: () -> Void
    let markOut: () -> Void
    let clearIn: () -> Void
    let clearOut: () -> Void
    @ViewBuilder let additionalControls: () -> AdditionalControls
    @State private var availableWidth: CGFloat = 460
    private var markerRowLayout: AnyLayout {
        availableWidth >= EditorControlLayout.markerRowWidth(inValue: inDisplay,
            outValue: outDisplay, textSize: textSize) ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                markerRowLayout {
                    Button(action: markIn) { Text("Mark In").editorFont(.body) }
                        .fixedSize()
                    Text("In: \(inDisplay)")
                        .monospacedDigit()
                    Button(action: clearIn) { Text("Clear In").editorFont(.body) }
                        .fixedSize()
                        .disabled(!hasIn)
                }
                markerRowLayout {
                    Button(action: markOut) { Text("Mark Out").editorFont(.body) }
                        .fixedSize()
                    Text("Out: \(outDisplay)")
                        .monospacedDigit()
                    Button(action: clearOut) { Text("Clear Out").editorFont(.body) }
                        .fixedSize()
                        .disabled(!hasOut)
                }

                additionalControls()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text("Markers").editorFont(.headline).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .disabled(!enabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Markers")
        .accessibilityIdentifier(identifier)
    }

}
