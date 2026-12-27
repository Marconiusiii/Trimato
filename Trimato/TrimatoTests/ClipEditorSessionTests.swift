import AppKit
import AVFoundation
import SwiftUI
import CoreMedia
import Testing
@testable import Trimato

@Suite("Clip editor sessions", .serialized)
struct ClipEditorSessionTests {
    @Test @MainActor func closingOneCuttingBoardCannotRefocusItWhileAnotherOpens() async throws {
        var closedEntries = 0
        var nextEntries = 0
        let closedFocus = ClipEditorEntryFocus(isWindowAvailable: { _ in true })
        let nextFocus = ClipEditorEntryFocus(isWindowAvailable: { _ in true })
        let first = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 100),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        let firstSlider = NativePlayheadSlider.PlayheadSlider()
        firstSlider.configureEntry(ClipEditorEntryRequest(owner: closedFocus, ready: false,
            willEnter: { closedEntries += 1 }, completed: {}))
        first.contentView = firstSlider
        first.close()
        // SwiftUI can still update a closed window's content before deallocation.
        firstSlider.configureEntry(ClipEditorEntryRequest(owner: closedFocus, ready: true,
            willEnter: { closedEntries += 1 }, completed: {}))

        let second = NSWindow(contentRect: first.frame, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        second.isReleasedWhenClosed = false
        let secondSlider = NativePlayheadSlider.PlayheadSlider()
        secondSlider.configureEntry(ClipEditorEntryRequest(owner: nextFocus, ready: true,
            willEnter: { nextEntries += 1 }, completed: {}))
        second.contentView = secondSlider
        defer { second.close(); firstSlider.dismantleEntry(); secondSlider.dismantleEntry() }
        for _ in 0..<30 { await Task.yield() }
        #expect(closedEntries == 0)
        #expect(nextEntries == 1)
        // Later edits must not recreate entry focus in either window.
        second.contentView = nil
        second.contentView = secondSlider
        secondSlider.configureEntry(ClipEditorEntryRequest(owner: nextFocus, ready: true,
            willEnter: { nextEntries += 1 }, completed: {}))
        for _ in 0..<30 { await Task.yield() }
        #expect(closedEntries == 0)
        #expect(nextEntries == 1)
    }

    @Test @MainActor func dismantledPlayheadCannotReattachOrRetainItsWindow() async {
        let focus = ClipEditorEntryFocus(isWindowAvailable: { _ in true })
        let slider = NativePlayheadSlider.PlayheadSlider()
        var entries = 0
        weak var releasedWindow: NSWindow?
        autoreleasepool {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 100),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            releasedWindow = window
            slider.configureEntry(ClipEditorEntryRequest(owner: focus, ready: true,
                willEnter: { entries += 1 }, completed: {}))
            window.contentView = slider
            slider.dismantleEntry()
            window.close()
            window.contentView = nil
        }
        slider.configureEntry(ClipEditorEntryRequest(owner: focus, ready: true,
            willEnter: { entries += 1 }, completed: {}))
        for _ in 0..<30 { await Task.yield() }
        #expect(entries == 0)
        #expect(releasedWindow == nil)
        #expect(slider.entryFocus == nil)
    }

    @Test @MainActor func deletionThenHomeAndSemicolonWorksAcrossTwoClipSessions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        var project = TrimatoProject()
        var asset = fixtureAsset(name: "Two Cutting Boards", duration: 2)
        asset.naturalWidth = nil; asset.naturalHeight = nil
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        for session in 0..<2 {
            let player = VideoPlayerViewModel(announcementHandler: { _ in })
            player.player.isMuted = true
            let source = MediaSource.native(url: url, asset: AVURLAsset(url: url), contentType: nil,
                mode: .nativePassthrough, hasVideo: false, hasAudio: true)
            player.load(url: url, preparedSource: source)
            defer { player.closeMedia() }
            for _ in 0..<500 where player.isLoadingMedia { try await Task.sleep(for: .milliseconds(10)) }
            try #require(player.hasMedia)
            player.scopeKeyboardCommands { true }
            player.setInMarker(at: CMTime(seconds: 0.5, preferredTimescale: 600))
            player.setOutMarker(at: CMTime(seconds: 1, preferredTimescale: 600))
            player.deleteSelection()
            for _ in 0..<500 where player.isApplyingEdit { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!player.isApplyingEdit)
            #expect(abs(player.duration - 1.5) < 0.01)
            if session == 0 {
                let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id),
                    segments: player.placementSourceSegments)
                context.placementFeedback = { _ in }
                context.place(.append)
                #expect(context.presentedError == nil)
            } else {
                for (character, code) in [("", UInt16(115)), (";", UInt16(41))] {
                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                        modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                        characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
                    #expect(player.handleKeyEvent(event) == nil)
                }
                for _ in 0..<500 where abs(player.currentTime) >= 0.001 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(abs(player.currentTime) < 0.001)
            }
            player.closeMedia()
        }
    }

    @Test @MainActor func unfocusedPlayheadExposesCompletedJumpImmediately() async throws {
        let slider = NativePlayheadSlider.PlayheadSlider()
        let cell = NativePlayheadSlider.PlayheadCell()
        slider.cell = cell
        slider.minValue = 0
        slider.maxValue = 1
        var moving = false
        func update(_ fraction: Double) {
            slider.updatePlaybackValue(fraction)
            cell.updateSpokenValue(format: { "\(Int(($0 * 100).rounded())) seconds" },
                feedback: .whenStopped, isMoving: { moving })
        }
        defer { cell.cancelPendingValue() }
        update(0)
        #expect(cell.accessibilityValue() as? String == "0 seconds")
        moving = true
        update(0.42)
        #expect(cell.accessibilityValue() as? String == "0 seconds")
        moving = false
        update(0.42)
        #expect(cell.accessibilityValue() as? String == "42 seconds")
        update(0.75)
        #expect(cell.accessibilityValue() as? String == "75 seconds")
        try await Task.sleep(for: .milliseconds(350))
        #expect(cell.accessibilityValue() as? String == "75 seconds")
    }

    @Test @MainActor func unfocusedPlayheadRetainsOnDemandFeedback() {
        let cell = NativePlayheadSlider.PlayheadCell()
        cell.doubleValue = 0.42
        cell.updateSpokenValue(format: { _ in "42 seconds" }, feedback: .onDemand, isMoving: { false })
        #expect(cell.accessibilityValue() as? String == "")
        cell.updateSpokenValue(format: { _ in "42 seconds" }, feedback: .whenStopped, isMoving: { false })
        #expect(cell.accessibilityValue() as? String == "42 seconds")
        cell.cancelPendingValue()
    }

    @MainActor private final class PlayheadActionRecorder: NSObject {
        var count = 0
        @objc func changed(_ sender: NSSlider) { count += 1 }
    }

    @Test @MainActor func playbackTicksKeepOneAccessibleValueWithoutSendingSliderActions() {
        let slider = NativePlayheadSlider.PlayheadSlider()
        let cell = NativePlayheadSlider.PlayheadCell()
        let actions = PlayheadActionRecorder()
        slider.cell = cell
        slider.minValue = 0
        slider.maxValue = 1
        slider.target = actions
        slider.action = #selector(PlayheadActionRecorder.changed(_:))
        var moving = false
        func update() {
            cell.updateSpokenValue(format: { "Frame \(Int(($0 * 300).rounded()))" },
                feedback: .whenStopped, isMoving: { moving })
        }
        update()
        #expect(cell.accessibilityValue() as? String == "Frame 0")
        moving = true
        // A query before SwiftUI's next update must not erase the value either.
        #expect(cell.accessibilityValue() as? String == "Frame 0")
        for frame in 1...300 {
            slider.updatePlaybackValue(Double(frame) / 300)
            update()
            #expect(slider.doubleValue == Double(frame) / 300)
            #expect(cell.accessibilityValue() as? String == "Frame 0")
            #expect(cell.accessibilityValueDescription() == "Frame 0")
        }
        #expect(actions.count == 0)
        moving = false
        update()
        #expect(cell.accessibilityValue() as? String == "Frame 300")
        cell.cancelPendingValue()
    }

    @Test @MainActor func directFrameAdjustmentStillSeeksAndNeverClearsTheAccessibleValue() {
        let slider = NativePlayheadSlider.PlayheadSlider()
        let cell = NativePlayheadSlider.PlayheadCell()
        let actions = PlayheadActionRecorder()
        slider.cell = cell
        slider.minValue = 0
        slider.maxValue = 1
        slider.frameStep = 0.1
        slider.target = actions
        slider.action = #selector(PlayheadActionRecorder.changed(_:))
        func update() {
            cell.updateSpokenValue(format: { "Frame \(Int(($0 * 10).rounded()))" },
                feedback: .whenStopped, isMoving: { false })
        }
        update()
        #expect(cell.accessibilityPerformIncrement())
        #expect(actions.count == 1)
        #expect(slider.doubleValue == 0.1)
        #expect(cell.accessibilityValue() as? String == "Frame 0")
        update()
        #expect(cell.accessibilityValue() as? String == "Frame 1")
        #expect(cell.accessibilityPerformDecrement())
        update()
        #expect(actions.count == 2)
        #expect(slider.doubleValue == 0)
        #expect(cell.accessibilityValue() as? String == "Frame 0")
        cell.cancelPendingValue()
    }

    @Test @MainActor func onDemandValueStaysEmptyThroughPlaybackAndAdjustment() {
        let slider = NativePlayheadSlider.PlayheadSlider()
        let cell = NativePlayheadSlider.PlayheadCell()
        slider.cell = cell
        slider.minValue = 0
        slider.maxValue = 1
        var moving = false
        for fraction in [0.0, 0.1, 0.2, 0.8] {
            slider.updatePlaybackValue(fraction)
            cell.beginAdjustment()
            cell.updateSpokenValue(format: { "Frame \(Int($0 * 100))" },
                feedback: .onDemand, isMoving: { moving })
            #expect(cell.accessibilityValue() as? String == "")
            #expect(cell.accessibilityValueDescription() == "")
            moving.toggle()
        }
        cell.cancelPendingValue()
    }

    @Test func jumpTimeInputAlwaysUsesHoursAndPreservesHiddenPrecision() throws {
        let input = JumpToTimeInput(position: 65.125, duration: 324, frameRate: 24, frames: false, milliseconds: false)
        #expect(input.initialText == "00:01:05")
        #expect(try input.destination(for: input.initialText) == 65.125)
        #expect(try input.destination(for: "00:02:03.5") == 123.5)
        #expect(try input.destination(for: "00:00:00") == 0)
        #expect(try input.destination(for: "00:05:24") == 324)
        for text in ["", "1:00", "00:60:00", "00:00:60", "-01:00:00", "00:00:nan", "00:00:1e2", "00:00:1.2.3"] {
            #expect(throws: JumpToTimeError.self) { try input.destination(for: text) }
        }
        do {
            _ = try input.destination(for: "00:05:25")
            Issue.record("An out-of-range time was accepted")
        } catch {
            #expect(error.localizedDescription == "That time is outside the timeline. Enter a time between zero and 5 minutes, 24 seconds.")
            #expect(!error.localizedDescription.contains(":"))
        }
    }

    @Test func jumpErrorsExplainFailureAndRespectMilliseconds() {
        for milliseconds in [false, true] {
            let input = JumpToTimeInput(position: 0, duration: 324.125, frameRate: 24,
                frames: false, milliseconds: milliseconds)
            do {
                _ = try input.destination(for: "invalid")
                Issue.record("An invalid timecode was accepted")
            } catch {
                #expect(error.localizedDescription == "The timecode format is invalid. Enter hours, minutes, and seconds separated by colons.")
            }
            do {
                _ = try input.destination(for: "00:05:25")
                Issue.record("An out-of-range time was accepted")
            } catch {
                let limit = milliseconds ? "5 minutes, 24 seconds, 125 milliseconds" : "5 minutes, 24 seconds"
                #expect(error.localizedDescription == "That time is outside the timeline. Enter a time between zero and \(limit).")
                #expect(!error.localizedDescription.contains(":"))
            }
            // Precision affects the error's presentation, not the valid seek range.
            #expect((try? input.destination(for: "00:05:24.125")) == 324.125)
            #expect(throws: JumpToTimeError.self) { try input.destination(for: "00:05:24.126") }
        }
    }

    @Test func jumpFrameNumbersSurviveTimelineTimeQuantization() {
        for rate in [24.0, 30, 60, 120, 24_000.0 / 1_001, 30_000.0 / 1_001, 60_000.0 / 1_001] {
            for frame in [0, 1, 2, 42, 100, 100_000] {
                let time = ProjectTime(seconds: Double(frame) / rate)
                #expect(JumpToTimeInput.frameNumber(seconds: time.seconds, rate: rate) == frame)
            }
        }
    }

    @Test func jumpFrameInputUsesFractionalRatesAndRejectsInvalidFrames() throws {
        for rate in [24.0, 25, 30, 60, 24_000.0 / 1_001, 30_000.0 / 1_001, 60_000.0 / 1_001] {
            let input = JumpToTimeInput(position: 0, duration: 10, frameRate: rate, frames: true, milliseconds: false)
            #expect(abs(try input.destination(for: "42") - 42 / rate) < 0.000001)
            #expect(try input.destination(for: "0") == 0)
            #expect(try input.destination(for: String(input.lastFrame)) <= 10)
            for text in ["-1", "1.5", "nan", "1e2", "", String(input.lastFrame + 1), String(repeating: "9", count: 40)] {
                do { _ = try input.destination(for: text); Issue.record("Invalid frame was accepted") }
                catch { #expect(error.localizedDescription.hasPrefix("That frame number is invalid. Enter a frame number between 0 and ")) }
            }
        }
    }

    @Test @MainActor func markedPlaybackIsOptInAndClearingEitherPointRestoresFullPlayback() {
        let player = VideoPlayerViewModel(announcementHandler: { _ in })
        let composition = AVMutableComposition()
        composition.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 10, preferredTimescale: 600)))
        player.player.replaceCurrentItem(with: AVPlayerItem(asset: composition))
        defer { player.closeMedia() }
        player.setInMarker(at: CMTime(seconds: 2, preferredTimescale: 600))
        player.setOutMarker(at: CMTime(seconds: 4, preferredTimescale: 600))
        #expect(!player.playsInOutRange)
        #expect(player.markedPlaybackRange == nil)
        #expect(player.player.currentItem?.forwardPlaybackEndTime.isValid == false)
        player.setPlaysInOutRange(true)
        #expect(player.markedPlaybackRange?.start.seconds == 2)
        #expect(player.player.currentItem?.forwardPlaybackEndTime.seconds == 4)
        #expect(player.player.currentItem?.reversePlaybackEndTime.seconds == 2)
        player.clearOut()
        #expect(!player.playsInOutRange)
        #expect(player.player.currentItem?.forwardPlaybackEndTime.isValid == false)
        player.setOutMarker(at: CMTime(seconds: 5, preferredTimescale: 600))
        player.setPlaysInOutRange(true)
        player.clearIn()
        #expect(!player.playsInOutRange)
        #expect(player.player.currentItem?.reversePlaybackEndTime.isValid == false)
        player.setPlaysInOutRange(true)
        #expect(!player.playsInOutRange)
    }

    @Test @MainActor func appendingRetainsMarkerCommandsWithoutAWindowFocusChange() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let player = VideoPlayerViewModel(announcementHandler: { _ in })
        player.player.isMuted = true
        let source = MediaSource.native(url: url, asset: AVURLAsset(url: url), contentType: nil,
            mode: .nativePassthrough, hasVideo: false, hasAudio: true)
        player.load(url: url, preparedSource: source)
        for _ in 0..<500 where player.isLoadingMedia { try await Task.sleep(for: .milliseconds(10)) }
        try #require(player.hasMedia)
        defer { player.closeMedia() }
        var active = true
        player.scopeKeyboardCommands { active }
        let router = ClipEditorCommandRouter()
        router.registerPlayer(player)
        var asset = fixtureAsset(name: "Append and clear", duration: 5)
        asset.naturalWidth = nil; asset.naturalHeight = nil
        var project = TrimatoProject(); project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id), segments: asset.sourceEdit)
        context.placementFeedback = { _ in }
        for _ in 0..<3 {
            player.setInMarker(at: CMTime(seconds: 1, preferredTimescale: 600))
            player.setOutMarker(at: CMTime(seconds: 3, preferredTimescale: 600))
            context.setSegments(player.placementSourceSegments)
            context.place(.append)
            #expect(router.activePlayer === player)
            #expect(player.canClearMarkers)
            for (key, code) in [("i", UInt16(34)), ("o", UInt16(31))] {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                #expect(player.handleKeyEvent(event) == nil)
            }
            #expect(player.inMarker == nil && player.outMarker == nil)
        }
        #expect(controller.project.duration == ProjectTime(seconds: 6))
        active = false
        #expect(router.activePlayer == nil)
    }

    @Test func externalOpenRequestRetainsTheSelectedFilename() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Network Interview.mov")
        try Data().write(to: url)

        let request = ExternalMediaOpenRequest(url: url)
        let resolvedURL = try request.resolvedURL()

        #expect(request.displayName == "Network Interview.mov")
        #expect(resolvedURL.lastPathComponent == "Network Interview.mov")
    }

    @Test @MainActor func securityScopedAccessIsBalancedAndIdempotent() {
        var starts = 0
        var stops = 0
        let access = SecurityScopedResourceAccess(
            url: URL(fileURLWithPath: "/tmp/Network Interview.mov"),
            startAccess: {
                starts += 1
                return true
            },
            stopAccess: { stops += 1 }
        )

        access.begin()
        access.begin()
        #expect(access.isAccessing)
        #expect(starts == 1)

        access.end()
        access.end()
        #expect(!access.isAccessing)
        #expect(stops == 1)
    }

    @Test @MainActor func mediaOpenFailureCanBePresentedAndDismissed() {
        let viewModel = VideoPlayerViewModel()
        let error = NSError(
            domain: "ExternalMediaOpenRoutingTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The network clip is unavailable."]
        )

        viewModel.reportMediaOpenFailure(error)
        #expect(viewModel.mediaOpenErrorMessage == "The network clip is unavailable.")

        viewModel.dismissMediaOpenError()
        #expect(viewModel.mediaOpenErrorMessage == nil)
    }

    @Test @MainActor func standaloneGetInfoRetainsTheOpenedFilenameImmediately() {
        let viewModel = VideoPlayerViewModel()

        viewModel.load(url: URL(fileURLWithPath: "/tmp/Interview Take 3.mov"))

        #expect(viewModel.sourceFilename == "Interview Take 3.mov")
    }

    @Test func entryFocusWaitsForLoadingAndSheetsAndDoesNotRepeatDuringEditing() {
        var focus = ClipEditorEntryFocusPolicy()
        let loading = focus.consume(ready: false, isKeyWindow: true, hasSheet: false)
        #expect(!loading)
        let sheet = focus.consume(ready: true, isKeyWindow: false, hasSheet: true)
        #expect(!sheet)
        let entry = focus.consume(ready: true, isKeyWindow: true, hasSheet: false)
        #expect(entry)
        let editing = focus.consume(ready: true, isKeyWindow: true, hasSheet: false)
        #expect(!editing)
        let inactive = focus.consume(ready: true, isKeyWindow: false, hasSheet: false)
        #expect(!inactive)
        let laterDialog = focus.consume(ready: true, isKeyWindow: true, hasSheet: false)
        #expect(!laterDialog)
        let reentry = focus.consume(ready: true, isKeyWindow: true, hasSheet: false)
        #expect(!reentry)
        let rebuilding = focus.consume(ready: false, isKeyWindow: true, hasSheet: false)
        #expect(!rebuilding)
        let rebuilt = focus.consume(ready: true, isKeyWindow: true, hasSheet: false)
        #expect(!rebuilt)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRIMATO_INTERACTION_TESTS"] == "1",
                   "Requires an unlocked macOS session with VoiceOver; set TRIMATO_INTERACTION_TESTS=1."),
          arguments: [true, false], ["source", "timeline", "editor"])
    @MainActor func nativeClipCommandsPreserveFocusThroughPreviewRebuilds(hasVideo: Bool, origin: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mediaURL = directory.appendingPathComponent(hasVideo ? "clip.mov" : "clip.m4a")
        var arguments = ["-hide_banner", "-nostdin", "-y"]
        if hasVideo { arguments += ["-f", "lavfi", "-i", "color=c=red:size=320x180:rate=24"] }
        arguments += ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "1"]
        if hasVideo { arguments += ["-c:v", "mpeg4"] }
        arguments += ["-c:a", "aac", mediaURL.path]
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: arguments)

        var project = TrimatoProject()
        project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 24)
        let source = MediaAssetRecord(name: "Focus regression", originalPath: mediaURL.path,
                                     duration: ProjectTime(seconds: 1), naturalWidth: hasVideo ? 320 : nil,
                                     naturalHeight: hasVideo ? 180 : nil, frameRate: hasVideo ? 24 : nil,
                                     hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(
                                        start: .zero, duration: ProjectTime(seconds: 1)))])
        project.media = [source]
        let clipID = try project.append(asset: source)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let editors = ClipEditorWindowCoordinator(controller: controller)
        let projectPreview = ProjectPlayerViewModel()
        let projectWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                                     styleMask: [.titled, .closable], backing: .buffered, defer: false)
        projectWindow.isReleasedWhenClosed = false
        projectWindow.contentViewController = NSHostingController(rootView: ClipSessionProjectViewer(
            controller: controller, preview: projectPreview, openClipEditor: editors.open))
        defer { projectWindow.close() }
        projectWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        for _ in 0..<100 {
            if projectWindow.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Do not bypass macOS shielding or count an inactive-window test as interaction proof.
        try #require(projectWindow.isKeyWindow, "macOS did not allow the test window to become key.")
        try #require(NSWorkspace.shared.isVoiceOverEnabled, "VoiceOver must be running for this interaction test.")
        let selection: EditorSelection
        switch origin {
        case "source": selection = .asset(source.id)
        case "timeline": selection = .timelineClip(clipID)
        default: selection = try #require(controller.editorClipSelection(at: .zero))
        }
		let previewIdentifier = hasVideo ? "trimato.cutting-board.frame" : ClipEditorAccessibilityIdentifier.playhead
        let existingWindows = Set(NSApp.windows.map(\.windowNumber))
        defer {
            for window in NSApp.windows where !existingWindows.contains(window.windowNumber) { window.close() }
        }
        editors.open(selection)
        let router = ClipEditorCommandRouter.shared
        for _ in 0..<1000 {
            if router.activeContext?.canPlace == true,
				focusedAccessibilityIdentifier() == previewIdentifier { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let context = try #require(router.activeContext)
        let editorWindow = try #require(context.hostWindow)
        try #require(context.editSelection == selection && context.canPlace)
		try #require(focusedAccessibilityIdentifier() == previewIdentifier)
        let responder = try #require(editorWindow.firstResponder)

        func checkFocus() throws {
            try #require(editorWindow.isKeyWindow)
            try #require(editorWindow.firstResponder === responder)
			try #require(focusedAccessibilityIdentifier() == previewIdentifier)
            try #require(projectWindow.attachedSheet == nil && editorWindow.attachedSheet == nil)
            try #require(router.activeContext === context && context.canPlace)
        }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: editorWindow.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
        }
        // Exercise native shuttling and markers before repeating native menu placements.
        try key("l", code: 37)
        try key("k", code: 40)
        try key("j", code: 38)
        try key("k", code: 40)
        try key("", code: 126, modifiers: .command)
        try await Task.sleep(for: .milliseconds(50))
        try key("i", code: 34)
        try key("", code: 125, modifiers: .command)
        try await Task.sleep(for: .milliseconds(50))
        try key("o", code: 31)
        try checkFocus()

        for (characters, code) in [("e", UInt16(14)), ("w", UInt16(13)), ("e", UInt16(14)), ("w", UInt16(13))] {
            let before = controller.project.tracks.flatMap(\.clips).count
            try key(characters, code: code)
            try #require(controller.project.tracks.flatMap(\.clips).count > before)
            // Sample throughout the rebuild, including SwiftUI's delayed updates.
            for tick in 0..<500 {
                try checkFocus()
                if tick >= 10 && !projectPreview.isPreparing { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!projectPreview.isPreparing && projectPreview.errorMessage == nil)
        }
        projectPreview.prepare(project: controller.project, mediaURLs: [:])
        for _ in 0..<500 {
            try checkFocus()
            if !projectPreview.isPreparing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!projectPreview.isPreparing && projectPreview.errorMessage != nil)
        #expect(projectPreview.presentedPreviewFailure == nil)
        try checkFocus()
    }

    @MainActor private func focusedAccessibilityIdentifier() -> String? {
        guard let element = NSApp.accessibilityFocusedUIElement as? NSObject,
              element.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return nil }
        return element.value(forKey: "accessibilityIdentifier") as? String
    }

    @Test(arguments: [true, false], [true, false])
    @MainActor func immediateAppendWaitsForEntryAndConfirmsOnce(hasVideo: Bool, marked: Bool) async throws {
        var project = TrimatoProject()
        let full = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 5)))
        let selected = marked ? SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1), duration: ProjectTime(seconds: 2))) : full
        let asset = MediaAssetRecord(name: "Append regression", originalPath: "/tmp/append-regression.mov",
            duration: ProjectTime(seconds: 5), naturalWidth: hasVideo ? 640 : nil,
            naturalHeight: hasVideo ? 480 : nil, frameRate: hasVideo ? 30 : nil,
            hasAudio: true, sourceEdit: [full])
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id), segments: [selected])
        var messages: [String] = []
        context.placementFeedback = { messages.append($0) }
        context.beginOpening()
        context.setKeyWindow(true)
        let router = ClipEditorCommandRouter()
        router.activate(context)
        router.perform(.append)
        #expect(controller.project.duration == .zero)
        #expect(messages.isEmpty)
        context.finishOpening()
        #expect(controller.project.duration == selected.duration)
        #expect(router.activeContext === context)
        for _ in 0..<50 where messages.isEmpty { await Task.yield() }
        #expect(messages == ["Clip appended"])
        context.finishOpening()
        #expect(controller.project.duration == selected.duration)
        // The same command after opening uses the same completion path.
        router.perform(.append)
        for _ in 0..<50 where messages.count < 2 { await Task.yield() }
        #expect(messages == ["Clip appended", "Clip appended"])
        #expect(controller.project.duration == selected.duration + selected.duration)
    }

    @Test @MainActor func closingBeforeEntryCancelsAnEarlyAppend() {
        let asset = fixtureAsset(name: "Cancelled append", duration: 5)
        var project = TrimatoProject()
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id), segments: asset.sourceEdit)
        context.beginOpening()
        context.place(.append)
        context.cancelPendingPlacements()
        context.finishOpening()
        #expect(controller.project.duration == .zero)
    }

    @Test @MainActor func clipMenuCommandsUseOnlyTheCurrentEditorAndRecoverAfterPreparation() throws {
		// The menu router checks the application's modal window, including when run outside the app.
		_ = NSApplication.shared
        func makeContext() -> ClipPlacementCommandContext {
            var project = TrimatoProject()
            let source = MediaAssetRecord(name: "Imported", originalPath: "/tmp/imported.mov",
                duration: ProjectTime(seconds: 5), naturalWidth: 640, naturalHeight: 480, frameRate: 30,
                hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(
                    start: .zero, duration: ProjectTime(seconds: 5)))])
            project.media = [source]
            let controller = ProjectController(document: ProjectDocument(project: project))
            return ClipPlacementCommandContext(controller: controller, editSelection: .asset(source.id),
                                                segments: source.sourceEdit)
        }
        let router = ClipEditorCommandRouter()
        let first = makeContext()
        let second = makeContext()
        first.setKeyWindow(true)
        router.activate(first)
        router.perform(.append)
        #expect(first.controller.project.primaryTimeline.count == 1)
        first.setKeyWindow(false)
        second.setKeyWindow(true)
        router.activate(second)
        router.deactivate(first)
        second.effectsReady = false
        #expect(router.isAvailable(.append))
        #expect(second.controller.project.primaryTimeline.isEmpty)
        second.effectsReady = true
        #expect(router.isAvailable(.append))
        router.perform(.append)
        #expect(second.controller.project.primaryTimeline.count == 1)
        #expect(first.controller.project.primaryTimeline.count == 1)
        for (command, action) in [(ClipEditorPlacementCommand.appendToTrack, PlacementAction.append),
                                  (.insertToTrack, .insert), (.overwriteOnTrack, .replaceRemainder)] {
            router.perform(command)
            #expect(second.trackPlacementAction == action)
            second.dismissTrackPlacement()
        }
        second.setKeyWindow(false)
        router.deactivate(second)
        #expect(ClipEditorPlacementCommand.allCases.allSatisfy { !router.isAvailable($0) })
    }

    @Test(arguments: [ClipEditorPlacementCommand.insert, .overwrite, .insertOnTopWithAudio, .insertOnTopOverAudio])
    @MainActor func clipMenuPlacementCommandsDispatchTheirActions(command: ClipEditorPlacementCommand) throws {
        var project = TrimatoProject()
        let source = MediaAssetRecord(name: "Imported", originalPath: "/tmp/imported.mov",
            duration: ProjectTime(seconds: 5), naturalWidth: 640, naturalHeight: 480, frameRate: 30,
            hasAudio: true, sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(
                start: .zero, duration: ProjectTime(seconds: 5)))])
        project.media = [source]
        _ = try project.append(asset: source)
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(source.id),
                                                 segments: [SourceSegment(sourceRange: ProjectTimeRange(
                                                    start: .zero, duration: ProjectTime(seconds: 1)))])
        let router = ClipEditorCommandRouter()
        context.setKeyWindow(true)
        router.activate(context)
        let before = controller.project
        router.perform(command)
        #expect(context.presentedError == nil)
        #expect(controller.project != before)
    }

    @Test func newTrackCommandsMatchTheSourceMediaStreams() {
        #expect(NewTrackSourceKind.availableKinds(hasVideo: true, hasAudio: true) == [.video, .audio])
        #expect(NewTrackSourceKind.availableKinds(hasVideo: true, hasAudio: false) == [.video])
        #expect(NewTrackSourceKind.availableKinds(hasVideo: false, hasAudio: true) == [.audio])
        #expect(NewTrackSourceKind.availableKinds(hasVideo: false, hasAudio: false).isEmpty)
        #expect(NewTrackSourceKind.audio.suggestedTrackName(
            sourceName: "Interview",
            sourceHasVideo: true
        ) == "Interview Audio")
    }

    @Test func spaceRemainsAvailableToNativeClipEditorControls() {
        #expect(ClipEditorKeyboardRouting.reservesSpace(
            isEditableText: false,
            accessibilityActions: ["AXPress"]
        ))
        #expect(ClipEditorKeyboardRouting.reservesSpace(
            isEditableText: true,
            accessibilityActions: []
        ))
        #expect(!ClipEditorKeyboardRouting.reservesSpace(
            isEditableText: false,
            accessibilityActions: ["AXIncrement", "AXDecrement"]
        ))
    }

    @Test func arrowKeysAdjustOnlyTheAudioFilterSliders() {
        let adjustableActions = ["AXIncrement", "AXDecrement"]
        #expect(ClipEditorKeyboardRouting.reservesArrowKeys(
            accessibilityIdentifier: ClipEditorAccessibilityIdentifier.audioSlider("gain"),
            accessibilityActions: adjustableActions
        ))
        #expect(!ClipEditorKeyboardRouting.reservesArrowKeys(
            accessibilityIdentifier: ClipEditorAccessibilityIdentifier.playhead,
            accessibilityActions: adjustableActions
        ))
        #expect(!ClipEditorKeyboardRouting.reservesArrowKeys(
            accessibilityIdentifier: ClipEditorAccessibilityIdentifier.audioSlider("gain"),
            accessibilityActions: ["AXPress"]
        ))
    }

    @Test func clipPlayheadUsesFrameOrAudioTimeSteps() {
        #expect(VideoPlayerViewModel.playbackFractionStep(duration: 10, frameRate: 25) == 0.004)
        #expect(VideoPlayerViewModel.playbackFractionStep(duration: 10, frameRate: 0) == 0.01)
        #expect(VideoPlayerViewModel.playbackFractionStep(duration: 0, frameRate: 25) == 1)
    }

    @Test func audioFilterSlidersUsePlainBoundedDecibelControls() {
        #expect(AudioClipControlSpecification.gainRange == -60...12)
        #expect(AudioClipControlSpecification.equalizerRange == -12...12)
        #expect(AudioClipControlSpecification.decibelStep == 1)
        #expect(AudioClipControlSpecification.visibleDecibels(-1) == "-1 dB")
        #expect(AudioClipControlSpecification.spokenDecibels(1) == "1 decibel")
        #expect(AudioClipControlSpecification.spokenDecibels(-2) == "-2 decibels")
    }

    @Test func editorNamesDistinguishAudioFromVideo() {
        #expect(ClipEditorMediaKind.name(hasVideo: false) == "Audio Cutting Board")
        #expect(ClipEditorMediaKind.name(hasVideo: true) == "Video Cutting Board")
    }

    @Test func neutralAudioSettingsRestoreTheOriginalPreview() {
        #expect(!AudioClipPreviewPlan.requiresRender(for: nil))
        #expect(!AudioClipPreviewPlan.requiresRender(for: .neutral))
        #expect(AudioClipPreviewPlan.requiresRender(for: AudioClipSettings(gainDecibels: 3)))
    }

    @Test @MainActor func sourceAudioFiltersAreCarriedIntoThePlacedTimelineClip() throws {
        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: .zero,
            duration: ProjectTime(seconds: 4)
        ))
        let asset = MediaAssetRecord(
            name: "Music",
            originalPath: "/tmp/music.wav",
            bookmarkData: nil,
            duration: ProjectTime(seconds: 4),
            naturalWidth: nil,
            naturalHeight: nil,
            frameRate: nil,
            hasAudio: true,
            sourceEdit: [segment]
        )
        var project = TrimatoProject()
        project.media = [asset]
        let trackID = project.createTrack(kind: .audio, name: "Music")
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(
            controller: controller,
            editSelection: .asset(asset.id),
            segments: [segment]
        )
        context.audioSettings = AudioClipSettings(gainDecibels: 3)

        let clipID = try #require(context.place(.append, onTrack: trackID))

        #expect(controller.project.timelineClip(id: clipID)?.audioSettings.gainDecibels == 3)
    }

    @Test @MainActor func videoSourceCanPlaceOnlyItsAudioOnAnAudioTrack() throws {
        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1),
            duration: ProjectTime(seconds: 3)
        ))
        let asset = MediaAssetRecord(
            name: "Interview",
            originalPath: "/tmp/interview.mov",
            bookmarkData: nil,
            duration: ProjectTime(seconds: 8),
            naturalWidth: 1_920,
            naturalHeight: 1_080,
            frameRate: 30,
            hasAudio: true,
            sourceEdit: [segment]
        )
        var project = TrimatoProject()
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(
            controller: controller,
            editSelection: .asset(asset.id),
            segments: [segment]
        )

        let clipID = try #require(context.createTrackAndPlace(
            .append,
            kind: .audio,
            name: "Interview Audio"
        ))

        let track = try #require(controller.project.tracks.first { track in
            track.clips.contains { $0.id == clipID }
        })
        let clip = try #require(controller.project.timelineClip(id: clipID))
        #expect(track.kind == .audio)
        #expect(clip.displayName == "Interview Audio")
        #expect(clip.segments == [segment])
        #expect(controller.project.format.width == nil)
        #expect(controller.project.format.height == nil)
    }

	@Test @MainActor func imageDestinationCreatesOneUndoablePlacement() throws {
		for action in [PlacementAction.append, .insert, .replaceRemainder] {
			let duration = ProjectTime(seconds: 5)
			let segment = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))
			let source = MediaAssetRecord(name: "Overlay", originalPath: "/tmp/Overlay.svg",
				duration: duration, naturalWidth: 64, naturalHeight: 32, frameRate: 30,
				hasAudio: false, sourceEdit: [segment], image: ImageAppearance())
			var project = TrimatoProject()
			project.media = [source]
			let primary = project.createTrack(kind: .video, name: "Primary Video")
			_ = try project.append(asset: source, segments: [segment], toTrack: primary)
			let controller = ProjectController(document: ProjectDocument(project: project))
			let undo = UndoManager()
			undo.groupsByEvent = false
			controller.installUndoManager(undo)
			controller.timelinePlayhead = ProjectTime(seconds: 2)
			let context = ClipPlacementCommandContext(controller: controller,
				editSelection: .asset(source.id), segments: [segment])
			context.imageSourceReady = true
			context.imageSeconds = 2.25
			context.imageDraft?.opacity = 63
			#expect(context.imageTrackID == primary)
			context.imageTrackID = nil
			context.newImageTrackName = "  "
			#expect(!context.hasImageDestination)
			context.place(action)
			#expect(controller.project == project)
			context.newImageTrackName = "Logo"
			#expect(controller.project == project)
			context.imageTrackID = primary
			#expect(context.newImageTrackName.isEmpty)
			context.imageTrackID = nil
			context.newImageTrackName = "Logo"
			undo.beginUndoGrouping()
			context.place(action)
			undo.endUndoGrouping()
			let destination = try #require(context.imageTrackID)
			#expect(destination != primary)
			let track = try #require(controller.project.track(id: destination))
			#expect(track.name == "Logo" && track.clips.count == 1)
			let clip = try #require(track.clips.first)
			#expect(clip.imageAppearance?.opacity == 63)
			#expect(clip.duration == ProjectTime(seconds: 2.25))
			#expect(clip.visibleTimelineStart == ProjectTime(seconds: action == .append ? 0 : 2))
			#expect(controller.project.asset(id: source.id) == source)
			#expect(!context.hasUncommittedChanges)
			undo.undo()
			#expect(controller.project == project)
			#expect(context.imageTrackID == nil && !context.hasImageDestination)
			undo.redo()
			#expect(context.imageTrackID == destination)
			#expect(controller.project.track(id: destination) == track)
			undo.beginUndoGrouping()
			context.place(.append)
			undo.endUndoGrouping()
			#expect(controller.project.tracks.count == project.tracks.count + 1)
			#expect(controller.project.track(id: destination)?.clips.count == 2)
		}
	}

    @Test @MainActor func creatingANamedTrackAndAppendingIsOneAtomicProjectChange() throws {
        let originalSegment = SourceSegment(sourceRange: ProjectTimeRange(
            start: .zero,
            duration: ProjectTime(seconds: 4)
        ))
        let trimmedSegment = SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 0.5),
            duration: ProjectTime(seconds: 2.5)
        ))
        let asset = MediaAssetRecord(
            name: "Music",
            originalPath: "/tmp/music.m4a",
            bookmarkData: nil,
            duration: ProjectTime(seconds: 4),
            naturalWidth: nil,
            naturalHeight: nil,
            frameRate: nil,
            hasAudio: true,
            sourceEdit: [originalSegment]
        )
        var project = TrimatoProject()
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(
            controller: controller,
            editSelection: .asset(asset.id),
            segments: [trimmedSegment]
        )
        context.audioSettings = AudioClipSettings(gainDecibels: -9)
        let initialRevision = controller.timelineContentRevision

        let clipID = try #require(context.createTrackAndPlace(
            .append,
            kind: .audio,
            name: "Music Bed"
        ))

        let track = try #require(controller.project.tracks.first { $0.name == "Music Bed" })
        #expect(track.kind == .audio)
        #expect(track.clips.map(\.id) == [clipID])
        #expect(track.clips.first?.segments == [trimmedSegment])
        #expect(track.clips.first?.audioSettings.gainDecibels == -9)
        #expect(controller.timelineContentRevision == initialRevision + 1)
    }

    @Test @MainActor func failedNamedTrackPlacementLeavesNoEmptyTrack() {
        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: .zero,
            duration: ProjectTime(seconds: 2)
        ))
        let asset = MediaAssetRecord(
            name: "Music",
            originalPath: "/tmp/music.m4a",
            bookmarkData: nil,
            duration: ProjectTime(seconds: 2),
            naturalWidth: nil,
            naturalHeight: nil,
            frameRate: nil,
            hasAudio: true,
            sourceEdit: [segment]
        )
        var project = TrimatoProject()
        project.media = [asset]
        _ = project.createTrack(kind: .audio, name: "Music Bed")
        let controller = ProjectController(document: ProjectDocument(project: project))
        let context = ClipPlacementCommandContext(
            controller: controller,
            editSelection: .asset(asset.id),
            segments: [segment]
        )
        let initialTrackCount = controller.project.tracks.count

        #expect(context.createTrackAndPlace(.append, kind: .audio, name: "Music Bed") == nil)
        #expect(controller.project.tracks.count == initialTrackCount)
        #expect(context.presentedError?.message.contains("not already used") == true)
    }

    @Test @MainActor func failedTrackPlacementProducesANamedDetailedDialog() {
        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: .zero,
            duration: ProjectTime(seconds: 4)
        ))
        let controller = ProjectController(document: ProjectDocument())
        let context = ClipPlacementCommandContext(
            controller: controller,
            editSelection: .asset(UUID()),
            segments: [segment]
        )

        #expect(context.place(.append, onTrack: UUID()) == nil)
        #expect(context.presentedError?.title == "Clip Could Not Be Appended to Track")
        #expect(context.presentedError?.message.contains("source clip is no longer available") == true)
    }

    @Test(arguments: [true, false]) @MainActor
    func sourceReopeningClearsMarkersAndPreservesAppendedTimelineRanges(hasVideo: Bool) throws {
        let savedRange = SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 1), duration: ProjectTime(seconds: 0.112)))
        let asset = MediaAssetRecord(name: "Session selection", originalPath: "/tmp/session.mov",
            duration: ProjectTime(seconds: 6), naturalWidth: hasVideo ? 640 : nil,
            naturalHeight: hasVideo ? 480 : nil, frameRate: hasVideo ? 24 : nil,
            hasAudio: true, sourceEdit: [savedRange])
        var project = TrimatoProject()
        project.media = [asset]
        let controller = ProjectController(document: ProjectDocument(project: project))
        let full = try #require(controller.segments(for: .asset(asset.id)))
        #expect(full.count == 1)
        #expect(full[0].sourceRange.start == .zero)
        #expect(full[0].duration == asset.duration)
        let context = ClipPlacementCommandContext(controller: controller, editSelection: .asset(asset.id), segments: full)
        let chosen = [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 2), duration: ProjectTime(seconds: 3)))]
        context.setSegments(chosen)
        #expect(controller.project == project)
        let clipID = try #require(context.place(.append, onTrack: nil))
        #expect(controller.project.timelineClip(id: clipID)?.segments == chosen)
        let reopened = ProjectController(document: ProjectDocument(project:
            try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(controller.project))))
        let sourceOpening = try ClipEditorOpeningConfiguration.make(
            segments: try #require(reopened.segments(for: .asset(asset.id))),
            sourceDuration: asset.duration, restoresSelection: false)
        #expect(sourceOpening.playbackSegments == nil)
        #expect(sourceOpening.inMarker == nil && sourceOpening.outMarker == nil)
        let timelineOpening = try ClipEditorOpeningConfiguration.make(
            segments: try #require(reopened.segments(for: .timelineClip(clipID))), sourceDuration: asset.duration)
        #expect(timelineOpening.inMarker == ProjectTime(seconds: 2))
        #expect(timelineOpening.outMarker == ProjectTime(seconds: 5))
        #expect(reopened.project.timelineClip(id: clipID)?.segments == chosen)
        let invalidLegacyRange = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 99)))
        let legacyOpening = try ClipEditorOpeningConfiguration.make(segments: [invalidLegacyRange],
            sourceDuration: asset.duration, restoresSelection: false)
        #expect(legacyOpening.playbackSegments == nil && legacyOpening.outMarker == nil)
    }

    @Test func oneSourceRangeOpensTheFullSourceWithSavedMarkers() throws {
        let segment = SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1),
            duration: ProjectTime(seconds: 3)
        ))

        let opening = try ClipEditorOpeningConfiguration.make(
            segments: [segment],
            sourceDuration: ProjectTime(seconds: 10)
        )

        #expect(opening.playbackSegments == nil)
        #expect(opening.inMarker == ProjectTime(seconds: 1))
        #expect(opening.outMarker == ProjectTime(seconds: 4))
    }

    @Test func multipleSourceRangesOpenAsTheCurrentEditedSequence() throws {
        let segments = [
            SourceSegment(sourceRange: ProjectTimeRange(
                start: .zero,
                duration: ProjectTime(seconds: 2)
            )),
            SourceSegment(sourceRange: ProjectTimeRange(
                start: ProjectTime(seconds: 5),
                duration: ProjectTime(seconds: 3)
            )),
        ]

        let opening = try ClipEditorOpeningConfiguration.make(
            segments: segments,
            sourceDuration: ProjectTime(seconds: 10)
        )

        #expect(opening.playbackSegments == segments)
        #expect(opening.inMarker == .zero)
        #expect(opening.outMarker == ProjectTime(seconds: 5))
    }

    @Test func markerSelectionMapsBackToTheOriginalSourceRange() {
        let timeline = ClipEditTimeline(sourceRanges: [
            CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600)),
            CMTimeRange(
                start: CMTime(seconds: 5, preferredTimescale: 600),
                duration: CMTime(seconds: 3, preferredTimescale: 600)
            ),
        ])

        let selected = timeline.sourceRanges(in: CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 600),
            duration: CMTime(seconds: 3, preferredTimescale: 600)
        ))

        #expect(selected == [
            CMTimeRange(
                start: CMTime(seconds: 1, preferredTimescale: 600),
                duration: CMTime(seconds: 1, preferredTimescale: 600)
            ),
            CMTimeRange(
                start: CMTime(seconds: 5, preferredTimescale: 600),
                duration: CMTime(seconds: 2, preferredTimescale: 600)
            ),
        ])
    }

    @Test func draftTracksRangesWithoutTreatingNewSegmentIdentifiersAsEdits() {
        let range = ProjectTimeRange(start: ProjectTime(seconds: 1), duration: ProjectTime(seconds: 3))
        var draft = ClipEditorDraft(segments: [SourceSegment(sourceRange: range)])

        draft.replace(with: [SourceSegment(sourceRange: range)])
        #expect(!draft.hasChanges)

        draft.replace(with: [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 2),
            duration: ProjectTime(seconds: 2)
        ))])
        #expect(draft.hasChanges)

        draft.commit()
        #expect(!draft.hasChanges)
    }
}

private struct ClipSessionProjectViewer: View {
    let controller: ProjectController
    let preview: ProjectPlayerViewModel
    let openClipEditor: (EditorSelection) -> Void
    @Namespace private var links

    var body: some View {
        ProjectViewerView(controller: controller, openClipEditor: openClipEditor,
                          workspacePaneLinks: links, viewModel: preview)
    }
}
