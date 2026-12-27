import AppKit
import SwiftUI
import AVFoundation
@testable import Trimato

@MainActor final class InvisibleSheetWindow: NSWindow {
    var attachments = 0
    var onAttach: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        // Prevent native sheet presentation from displaying anything on screen.
        // Do not replace beginSheet, endSheet, SwiftUI dismissal, or onDismiss.
        sheetWindow.alphaValue = 0
        sheetWindow.ignoresMouseEvents = true
        attachments += 1
        super.beginSheet(sheetWindow, completionHandler: handler)
        onAttach?()
    }
}

@main struct AudioEditorHandoffCheck {
	@MainActor static func checkPreview(_ window: NSWindow, name: String, video: Bool) {
		window.contentView?.layoutSubtreeIfNeeded()
		var seen = Set<ObjectIdentifier>()
		var elements = [String]()
		func walk(_ item: NSObject) {
			guard seen.insert(ObjectIdentifier(item)).inserted else { return }
			func read(_ key: String) -> Any? {
				item.responds(to: NSSelectorFromString(key)) ? item.value(forKey: key) : nil
			}
			let id = read("accessibilityIdentifier") as? String ?? ""
			let role = read("accessibilityRole") as? String ?? ""
			if id == "trimato.cutting-board.frame" {
				precondition(role == "AXImage")
				elements.append("preview")
			}
			if role == "AXSlider", id == ClipEditorAccessibilityIdentifier.playhead || id == "trimato.track-editor.playhead" {
				elements.append("slider")
			}
			for child in read("accessibilityChildren") as? [NSObject] ?? [] { walk(child) }
		}
		walk(window.contentView!)
		func playheads(_ view: NSView) -> [NativePlayheadSlider.PlayheadSlider] {
			if let slider = view as? NativePlayheadSlider.PlayheadSlider { return [slider] }
			return view.subviews.flatMap(playheads)
		}
		let targets = playheads(window.contentView!)
		precondition(targets.count == 1 && targets[0].entryFocus?.window === window,
			"Expected one opening playhead attached to the board window")
		precondition(elements == (video ? ["preview", "slider"] : ["slider"]), "\(name) order \(elements)")
		print("PASS: \(video ? "video preview and playhead" : "audio playhead") for \(name)")
	}

    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
		setbuf(stdout, nil)
        NSApplication.shared.finishLaunching()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("movie.mov")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=black:s=32x32:r=30:d=2", "-f", "lavfi", "-i",
            "anullsrc=r=48000:cl=stereo", "-t", "2", "-c:v", "mpeg4", "-c:a", "aac", url.path])
        let range = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2)))
        let movie = MediaAssetRecord(name: "Movie", originalPath: url.path, duration: ProjectTime(seconds: 2),
            naturalWidth: 32, naturalHeight: 32, frameRate: 30, hasAudio: true, sourceEdit: [range])
        var project = TrimatoProject()
		project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 30)
        project.media = [movie]
        let audio = TimelineClip(assetID: movie.id, name: "Sound", segments: [range])
        var extra = TimelineClip(assetID: movie.id, name: "Other sound", segments: [range])
        extra.filters = [ClipFilter(kind: .plateReverb)]
        let video = TimelineClip(assetID: movie.id, name: "Picture", segments: [range])
        project.tracks = [TimelineTrack(name: "Primary Audio", kind: .audio, role: .primaryAudio, clips: [audio]),
            TimelineTrack(name: "Other audio", kind: .audio, role: .additional, clips: [extra]),
            TimelineTrack(name: "Primary Video", kind: .video, role: .primaryVideo, clips: [video])]
        if CommandLine.arguments.count > 1 {
            project = try JSONDecoder().decode(TrimatoProject.self,
                from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        }
        let controller = ProjectController(document: ProjectDocument(project: project))
        let candidates = CommandLine.arguments.count > 1
            ? project.tracks.filter { $0.kind == .audio && $0.role == .primaryAudio }.flatMap { $0.clips }
            : [video, audio, extra, audio, extra]
		for (index, clip) in candidates.enumerated() {
			UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
			UserDefaults.standard.setVolatileDomain([AppPreferenceKey.showAudioWaveforms: index > 2],
				forName: UserDefaults.argumentDomain)
            let openingAsset = project.asset(id: clip.assetID)!
            let openingSegments = clip.segments
            let context = ClipPlacementCommandContext(controller: controller, editSelection: .timelineClip(clip.id), segments: openingSegments)
			let window = InvisibleSheetWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            context.hostWindow = window
            window.contentViewController = NSHostingController(rootView: SourceClipEditorView(controller: controller,
				asset: openingAsset, editSelection: .timelineClip(clip.id), initialSegments: openingSegments, commandContext: context)
				.environment(\.accessibilityEnabled, true))
			window.setContentSize(NSSize(width: 900, height: 760))
			window.orderBack(nil)
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while window.attachments == 0 || window.attachedSheet != nil {
				precondition(!NSApp.isActive && !window.isKeyWindow &&
					NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier)
                precondition(ContinuousClock.now < deadline, "Handoff stuck for \(clip.name), effects ready=\(context.effectsReady)")
                try await Task.sleep(for: .milliseconds(20))
            }
            print("PASS: actual editor preparation sheet dismissed for \(clip.name)")
			checkPreview(window, name: clip.name, video: clip.id == video.id)
            window.orderOut(nil)
            window.close()
        }

		guard CommandLine.arguments.count == 1 else { return }
		for i in project.tracks.indices where project.tracks[i].role != .additional {
			var second = project.tracks[i].clips[0]
			second.id = UUID()
			second.timelineStart = ProjectTime(seconds: 2)
			project.tracks[i].clips.append(second)
		}
		let trackController = ProjectController(document: ProjectDocument(project: project))
		for track in project.tracks where track.role != .additional {
			for selected in [false, true] {
				let session = TrackEffectsSession(controller: trackController, track: track,
					selectedIDs: selected ? Set(track.clips.map(\.id)) : nil)
				_ = try session.previewProject()
				let player = ProjectPlayerViewModel()
				player.player.isMuted = true
				let window = InvisibleSheetWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 760),
					styleMask: [.titled], backing: .buffered, defer: false)
				window.isReleasedWhenClosed = false
				window.alphaValue = 0
				window.ignoresMouseEvents = true
				window.contentViewController = NSHostingController(rootView: TrackCuttingBoardView(session: session, player: player)
					.environment(\.accessibilityEnabled, true))
				window.setContentSize(NSSize(width: 900, height: 760))
				window.orderBack(nil)
				let deadline = ContinuousClock.now.advanced(by: .seconds(20))
				while !player.canControlPlayback || player.isPreparing {
					precondition(!NSApp.isActive && !window.isKeyWindow)
					precondition(ContinuousClock.now < deadline, player.errorMessage ?? "Track preparation timed out")
					try await Task.sleep(for: .milliseconds(20))
				}
				checkPreview(window, name: track.name, video: track.kind == .video)
				window.orderOut(nil)
				window.close()
			}
		}
	}
}
