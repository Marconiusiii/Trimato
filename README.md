# Trimato

Trimato is an accessibility-first audio and video editor for macOS, designed for keyboard and VoiceOver use. Trim clips, arrange a project, write captions, record narration and audio description, mix sound, and export your finished work.

[Download Trimato on the Mac App Store.](https://apps.apple.com/us/app/trimato/id6800439337?mt=12)

Created by Marco Salsiccia.

Trimato is free, with optional support. Choose Support Trimato from the Trimato menu or welcome window to support future updates. Every editing feature is available without a purchase. After completion, choose Done in the Thank you sheet to return to Support. Close the Support window with Close, Escape, or Command+W.

## Features

- Import photos and graphics supported by macOS, including TIFF, WebP, compatible camera RAW files, SVG graphics, and the first page of a PDF. Animated images import as stills. Use the Image Cutting Board to set duration, sizing, placement, transparency, and blending over video. Adjust sliders with the arrow keys, use Shift for larger steps, or press Return or click the value for exact entry.

- Edit standalone audio and video clips or arrange multiple tracks in a saved `.trimato` project.
- Mark ranges, split and trim clips, and make non-destructive edits that preserve the original media. Confirm deletion of populated tracks and continue through Timeline Clips after removing content.
- Navigate numbered edit points in the Cutting Board and adjust the source boundaries on either side of a cut, with Undo and Redo.
- Reuse completed filter processing across previews and exports. Manage cached media in Settings > Storage.
- Work with portrait or landscape video, step through individual frames or jump ten frames with Shift-Arrow, and edit audio with optional static waveforms. Jump to an exact time or frame from the timecode button.
- Write and time captions with Captioner, import SRT and WebVTT files, and export captions as separate files or include them in the video.
- Use an SRT or WebVTT transcript to navigate a recording in Trim a Clip or a Cutting Board. Cut the recording, export the retimed captions, or append them with the clip to a project.
- Record audio description with Describer and narration with Voicer. Adjust voice levels, match loudness, and reduce other audio during descriptions.
- Use Generator, transition tools, Captioner, Describer, and Voicer beside the main video preview. Mix audio live and loop an In–Out range in a separate Mixer window.
- Mix audio tracks with volume, mute, solo, pan, stereo balance, stereo width, and channel routing controls.
- Connect clips with fades, wipes, slides, covers, reveals, circles, or pixel dissolves. Choose transition direction, color, and easing where available, and set audio transitions independently with Linear or Equal Power crossfades.
- Create titles, lower thirds, backgrounds, gradients, and silence. Add Bleach Bypass and Technicolor video filters or room and Plate Reverb audio effects.
- Preview filter changes in the Cutting Board, then choose Update Clip to save them to the timeline clip. Video filters preserve the clip's audio during playback and clip export.
- Tap out absolute markers with M or chapter boundaries with Option-M. Export a chapter text file for your YouTube video description.
- Export a full-resolution PNG from the playhead, or export web video with a poster, optional captions, and an HTML embed fragment.
- Export individual audio and video tracks as separate, synchronized files for the whole timeline or a marked range.
- Export video in H.264, HEVC, or ProRes, and audio in AAC, Apple Lossless, FLAC, or WAV. Preserve HDR and compatible iPhone Spatial Audio in supported exports. H.264 exports convert HDR to standard video automatically. Choose the video quality, resolution, frame rate, and bitrate for delivery, or save a ProRes master with optional transparency in ProRes 4444. The movie size estimate includes picture and sound.

## Requirements

- macOS Sonoma 14 or later.
- An Apple silicon or Intel Mac.
- Xcode to build the app from source.

## Getting started

Choose Trim a Clip on the welcome screen to edit a single file, New Project to arrange media, or Open Project to continue saved work.

In a project, use Project Source to organize media, Editor to preview it, and Timeline to arrange clips. Open audio or video on its Cutting Board to trim it. Activate the timecode button after the playhead slider to open Jump to Time. Enter a time or frame number, then choose Jump to move and focus the playhead. Home and End jump to the timeline start and end; Fn-Left Arrow and Fn-Right Arrow provide the same commands. Open Generator, Transitions, Quick Fade, Quick Cross Dissolve or Cross Fade, Captioner, Describer, or Voicer in the Tool pane, or open Mixer in its separate window. Trimato requests microphone access when you first open Describer or Voicer. Enable export notifications in Settings > General. Choose Settings to configure recording devices, playback, timecode feedback and style, optional waveforms, and storage preferences.

Project windows fill the screen’s usable area, with adjustable panes for the video preview and timeline. Use the Mac’s full-screen command for system full screen. Settings > Accessibility > Interface Text Size enlarges workspace text up to 200%; controls adapt to the available space within the panes.

Cutting Board playback continues beyond In and Out points by default. Select Play In–Out Range to audition only the marked section. Clear points with Option-I and Option-O as you work. Deleting a timeline transition asks for confirmation.

Deleting material from inside a clip creates a numbered edit point at the join. With focus on the Cutting Board's Clip playhead, use semicolon and apostrophe to navigate edit points, then press Enter at a join to adjust its In and Out values using the original clip's times or frame numbers. Choose Apply to update the cut. Invalid values show correction messages beside the fields; Edit > Undo and Redo reverse or reapply an adjustment.

Generated images and silence can supply the additional media needed for adjoining transitions while keeping the timeline length unchanged.

Press Command-E to open the Exporter. Check the file name and Export Destination, choose your output and format, then choose Export. Set the default in Settings > Storage > Export Destination. Project Folder creates Exports beside your project. Custom Folder uses one destination for all projects. Choose When Exporting remembers the last folder used with that option across projects.

Choose Audio Only or Video Only to export a full mix or picture, individual tracks, or both. Choose Individual Video and Audio Tracks to save each selected track in its own file. [Learn how to export tracks.](Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj/saving-and-exporting.html#individual-tracks)

For a smaller workshop recording, choose Audio Only, Compressed audio (M4A AAC), then Speech, standard. Review the estimated size for the selected range. Expand Audio settings to choose channels, sample rate, and an available AAC bitrate. Default keeps the usual export behavior. [Compare audio export options in the Manual.](Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj/saving-and-exporting.html#audio-quality)

If a project export stalls, choose Save Export Report in the export window or Help > Save Export Report after reopening Trimato. Save the report before starting another project export. Trimato keeps the latest report locally and sends nothing automatically.

For editing instructions and keyboard shortcuts, open the Trimato Manual from the app's Help menu. Help buttons open the topic for the current tool or Settings page.

- [Browse the Manual source.](Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj/index.html)
- [Read the keyboard shortcut reference.](Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj/keyboard-shortcuts.html)

## Adjusting values

In the Mixer, effects, Cutting Boards, recording controls, generators, and transitions, use the arrow keys for one increment or Shift-Arrow for ten. Press Return or click the displayed number to enter a value. Press Return to apply it or Escape to cancel. VoiceOver also offers Enter Value in the Actions menu.

## Trimato design system

Use the shared numerical adjustment control for bounded, adjustable settings. Give each setting a visible label, range, increment, unit, and the precision it needs. Keep the displayed units separate from stored values. For example, Mixer pan uses signed percentages while the project stores a ratio. Keep timecode navigation, color entry, and choices such as export formats in their dedicated controls.

The adjustment uses Trimato’s text size and accent color. The native slider and its temporary text field share the same label. Keep one editable control in the navigation order, preserve the original value on Escape, and let the active control handle its keys before playback shortcuts.

## Building from source

1. Clone or download this repository.
2. Open `Trimato/Trimato.xcodeproj` in Xcode.
3. Select the `Trimato` scheme and My Mac as the destination.
4. Configure signing for your development team if needed.
5. Build and run with Command-R.

Before a Release build or Xcode archive, run the release-preparation check from the repository root:

```sh
./Trimato/prepare-release.sh
```

This checks the bundled FFmpeg and FFprobe versions against the build pin and reports the latest official maintenance and stable releases. An unavailable check or an outstanding maintenance update stops preparation. A newer release series is reported for compatibility review; nothing is automatically upgraded. The local installer runs this check too. Ordinary Xcode builds and archives do not contact the release server automatically, so run this step before archiving in Xcode.

To create a Release build after that check:

```sh
xcodebuild \
  -project Trimato/Trimato.xcodeproj \
  -scheme Trimato \
  -configuration Release \
  -destination 'platform=macOS' \
  build
```

To install a local Release build, quit Trimato and run:

```sh
./Trimato/install-local.sh
```

The installer replaces `/Applications/Trimato.app` with the new build and registers it for Finder's Open With menu.

## Testing

Run the app test suite from the repository root:

```sh
xcodebuild \
  -project Trimato/Trimato.xcodeproj \
  -scheme Trimato \
  -destination 'platform=macOS' \
  -only-testing:TrimatoTests \
  test
```

Run the background media and file-handling tests without launching the app:

```sh
swift test --scratch-path /tmp/trimato-media-tests
```

## Repository layout

- `Trimato/Trimato`: App source and bundled Manual.
- `Trimato/TrimatoTests`: App tests.
- `BackgroundTests`: Background media and file-handling tests.
- `Trimato/Trimato.xcodeproj`: Xcode project.
- `Trimato/ThirdParty/FFmpeg`: Bundled FFmpeg tools, build notes, and license.
- `Trimato/install-local.sh`: Local build installer.

## Privacy

Editing and media processing happen locally on your Mac. Trimato has no accounts, advertising, analytics, or tracking.

## Support and contributions

Bug reports, accessibility feedback, and contributions are welcome. For a bug report, include the Trimato version, macOS version, media format, steps to reproduce the problem, and any assistive technology involved.

- [Open a GitHub issue.](https://github.com/Marconiusiii/Trimato/issues)
- [Email Marco Salsiccia.](mailto:marco@marconius.com)

## License and third-party software

Trimato's original source code is available under the [MIT License.](LICENSE)

The bundled FFmpeg and ffprobe tools are licensed separately under the GNU Lesser General Public License version 2.1 or later.

- [Read the FFmpeg distribution and build notes.](Trimato/ThirdParty/FFmpeg/README.md)
- [Read the bundled LGPL license.](Trimato/ThirdParty/FFmpeg/COPYING.LGPLv2.1)

## Performance development

Version 1.11.0 prepares folder imports in the background with up to four files in progress, reads exact frame timing near the Cutting Board playhead, and reuses completed filter renders. Export supplies samples when AVFoundation is ready, with separate video and audio inputs and bounded progress reporting. Intel FFmpeg builds enable NASM assembly routines with runtime processor detection.

[Read the performance measurements and validation notes.](BackgroundChecks/Performance-1.11.md)
