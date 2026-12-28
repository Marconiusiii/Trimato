# Edit Trimato Help

Trimato Help is stored in:

`Trimato/Trimato/Trimato.help/Contents/Resources/en.lproj`

Each Help topic is a separate HTML file. Open the file whose name matches the topic you want to change, then edit the content inside its `main` element.

## Topic files

- `index.html`: Help landing page, opening Quick Start link, and topic links.
- `quickstart.html`: Friendly first-project workflow and the first listed Help topic.
- `workspace.html`: Project, Editor, Timeline, and Command-I Get Info.
- `projects-and-media.html`: Projects, importing, folders, and relinking.
- `storage-and-temporary-media.html`: Projects, playback proxies, temporary renders, storage limits, and cleanup.
- `clip-editor.html`: Cutting Boards, image adjustments, transcript navigation, and creating a project from a clip.
- `playback-and-markers.html`: Playback, navigation, In, and Out.
- `timeline-editing.html`: Timeline placement, blading, arrangement, deletion, and connected captions.
- `captioner.html`: Writing, connecting, moving, importing, and finalizing captions, including linked caption files.
- `saving-and-exporting.html`: Saving, project export, clip export, and progress.
- `keyboard-shortcuts.html`: Shortcut tables.
- `voiceover.html`: VoiceOver workflow.
- `filters.html`: Video and audio effects, including Plate Reverb controls.
- `mixer.html`: The separate Mixer window, live adjustments, and looping.
- `settings-accessibility.html`: Timecode feedback, style, and milliseconds.
- `troubleshooting.html`: Recovery steps and problem reports.
- `trimato-help.css`: Shared appearance.

## Write a Help topic

Use the image editing section of `clip-editor.html` as the voice reference. Lead with the action, name the control, and explain what changes. Keep instructions specific to Trimato.

1. Give the page one `h1` heading.
2. Use `h2` for sections beneath the page heading.
3. Use paragraphs for short explanations.
4. Use numbered lists for procedures.
5. Use bulleted lists for choices or short reference items.
6. Describe what a control does, how to use it, and the result.
7. Use the same control and menu names shown in Trimato.
8. Do not add ARIA, JavaScript, decorative symbols, or instructions that require sight.
9. State the action and result without explaining design intent, implementation choices, announcement priority, focus-management rationale, or testing details.

## Add a topic

1. Duplicate an existing topic file.
2. Change its `title`, description, `h1`, and `main` content.
3. Add a link to the new file in `index.html`.
4. Add related-topic links where useful.
5. Rebuild the Help index.

## Build and validate Help

The Xcode build runs `build-help.py` to validate local links and contextual destinations, generate a versioned Help bundle, and validate its search index. The bundled pages must match the current source.

To refresh the source Help index as well, run from the repository root:

```sh
./Trimato/build-help-index.sh
```

Commit the updated `Trimato.helpindex` with the edited HTML files.
