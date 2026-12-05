import AppKit
import SwiftUI

enum AboutInformation {
    static let copyright = "© 2026 Marco Salsiccia"
    static let ffmpegAcknowledgment = "Includes FFmpeg \(FFmpegRunner.bundledVersion), licensed under the GNU Lesser General Public License version 2.1 or later."

    static func versionText(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        return "Version \(version) (\(build))"
    }
}

struct AboutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: EditorTheme.sectionSpacing) {
            Image("TrimatoBrand")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            Text("Trimato")
                .editorFont(.largeTitle, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

            Text(AboutInformation.versionText())
                .foregroundStyle(EditorTheme.secondaryText)

            Text(AboutInformation.copyright)

            Divider()

            Text(AboutInformation.ffmpegAcknowledgment)
                .multilineTextAlignment(.center)
                .foregroundStyle(EditorTheme.secondaryText)

            Text("Includes the RNNoise speech model under the BSD 3-Clause license.")
                .multilineTextAlignment(.center)
                .foregroundStyle(EditorTheme.secondaryText)

            Link("Visit the FFmpeg website", destination: URL(string: "https://ffmpeg.org/")!)

            Link("Privacy policy", destination: URL(string: "https://marconius.com/trimato/privacy/")!)

            Button("View Third-Party Licenses") {
                openWindow(id: "ffmpeg-license")
            }
        }
        .frame(minWidth: 420, idealWidth: 460)
        .padding(EditorTheme.dialogPadding)
        .editorAppearance()
        .background(EditorTheme.controlSurface)
    }
}

struct FFmpegLicenseView: View {
    private let licenseText: String = {
        guard let url = Bundle.main.url(forResource: "COPYING.LGPLv2.1", withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "The bundled FFmpeg license could not be loaded."
        }
        let modelLicenseURL = Bundle.main.url(forResource: "RNNoise-LICENSE", withExtension: "txt")
            ?? Bundle.main.url(forResource: "RNNoise-LICENSE", withExtension: "txt", subdirectory: "Models")
        let modelLicense = modelLicenseURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "The bundled RNNoise license could not be loaded."
        return "FFmpeg\n\n" + text + "\n\nRNNoise Speech Model\n\n" + modelLicense
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Third-Party Licenses")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(20)

            Divider()

            ScrollView {
                Text(licenseText)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
        }
        .background(EditorTheme.workspace)
    }
}
