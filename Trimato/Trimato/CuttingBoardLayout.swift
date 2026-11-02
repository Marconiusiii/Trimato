import SwiftUI

// Both clip and track editors use this fixed preview/control hierarchy.
struct CuttingBoardLayout<Preview: View, Controls: View>: View {
    let heading: String?
    let compact: Bool
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        VStack(spacing: 0) {
            if let heading {
                Text(heading)
                    .editorFont(.title2)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(EditorTheme.controlSurface)
            }
            preview()
            controls().fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 640, minHeight: compact ? 280 : 480)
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
                    .buttonStyle(.bordered)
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
                .foregroundStyle(EditorTheme.accent(for: accentChoice))
                .disabled(!enabled)
                .padding(.bottom, 8)
                Toggle("Play In–Out Range", isOn: $playsRange)
                    .toggleStyle(.checkbox)
                    .disabled(!canPlayRange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 4)
        } label: {
            Text("Playback").accessibilityHidden(true)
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
