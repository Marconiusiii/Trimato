# Trimato

Trimato is a Blind-first audio and video editor for macOS, built with Swift, SwiftUI, AppKit, and AVFoundation. VoiceOver accessibility and keyboard editing are fundamental to its design.

Created by Marco Salsiccia.

[Download Trimato on the Mac App Store](https://apps.apple.com/us/app/trimato/id6800439337?mt=12) or [browse the Manual](Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj/index.html).

## Requirements

Trimato runs on macOS 14 or later. To build it, use a Mac with Xcode installed. The repository includes FFmpeg and ffprobe for Apple silicon and Intel.

## Build and run

1. Clone the repository and open [Trimato.xcodeproj](Trimato/Trimato.xcodeproj) in Xcode.
2. Select the Trimato scheme and My Mac as the destination.
3. If Xcode requests a signing team, select yours under Signing & Capabilities.
4. Press Command-R.

## Testing

Run the standalone media and file tests from the repository root without launching Trimato.

```sh
swift test --scratch-path appStore/testing/SwiftPM
```

For the app tests, open Xcode’s Test navigator and run TrimatoTests. These tests launch Trimato. The Swift package covers a subset of the app and has its own tests.

## Project structure

- [App source](Trimato/Trimato) and [app tests](Trimato/TrimatoTests)
- [Standalone tests](BackgroundTests) and [media and accessibility checks](BackgroundChecks)
- [Help authoring guide](Trimato/HELP_AUTHORING.md)

## Accessibility and contributions

Use native controls and the shared design system. Check keyboard operation and VoiceOver behavior when changing the interface. Report what you tested and any limitations.

[Open an issue](https://github.com/Marconiusiii/Trimato/issues) with the Trimato and macOS versions, steps to reproduce, and any relevant media formats or assistive technology.

## Release preparation

Before a Release build or archive, check the bundled FFmpeg tools from the repository root.

```sh
./Trimato/prepare-release.sh
```

The script checks upstream releases and reports updates without installing them.

## License

Trimato’s original code uses the [MIT License](LICENSE). The bundled FFmpeg tools use the [LGPL 2.1 or later](Trimato/ThirdParty/FFmpeg/COPYING.LGPLv2.1). See the [FFmpeg build and distribution notes](Trimato/ThirdParty/FFmpeg/README.md).
