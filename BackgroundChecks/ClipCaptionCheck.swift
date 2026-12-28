import AppKit
import AVFoundation
@testable import Trimato

// Pass a new scratch directory and the directory holding the Festive Folding fixtures.
@main @MainActor struct ClipCaptionCheck {
	static func t(_ seconds: Double) -> ProjectTime { ProjectTime(seconds: seconds) }
	static func span(_ start: Double, _ end: Double) -> CMTimeRange {
		CMTimeRange(start: t(start).cmTime, end: t(end).cmTime)
	}
	static func main() async throws {
		NSApplication.shared.setActivationPolicy(.prohibited)
		setbuf(stdout, nil)
		let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
		let assets = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
		let movie = assets.appendingPathComponent("Festive Folding Trimmed.mp4")
		let length = try await AVURLAsset(url: movie).load(.duration)
		let timeline = ClipEditTimeline(sourceDuration: length)
		var edited = timeline
		try edited.delete(editedRange: span(2, 19))
		for format in CaptionFileFormat.allCases {
			let file = movie.deletingPathExtension().appendingPathExtension(format.fileExtension)
			let original = try Data(contentsOf: file)
			let input = try CaptionFileCodec.decode(data: original, format: format)
			let captions = ClipCaptionSession()
			captions.limit = ProjectTime(length)
			captions.update(timeline.sourceRanges)
			await captions.load(file)
			guard captions.failure == nil else { throw ExportProblem(captions.failure!.message) }
			precondition(captions.cues.count == input.count)
			captions.update(edited.sourceRanges)
			let after = captions.cues
			precondition(after[0].end == t(2) && after[1].start == t(2))
			let point = VideoPlayerViewModel.timelineDestination(from: .zero, movingForward: true, duration: edited.duration,
				inMarker: nil, outMarker: nil, sourceRanges: edited.sourceRanges, captions: after)
			precondition(point?.caption == after[1].text && point?.editNumber == 1)
			captions.update(timeline.sourceRanges)
			precondition(captions.cues.map(\.start) == input.map(\.start))
			captions.update(edited.sourceRanges)
			precondition(captions.cues == after)
			let selected = CaptionFileCodec.cues(after, within: ProjectTimeRange(span(1,4)))
			precondition(selected.first?.start == .zero && selected[0].end == t(1))
			let session = ExporterSession(.clip, origin: nil, name: "Sample", urls: [:],
				formats: [.original, .compactMP4, .m4a], clipCaptions: selected)
			session.clip = { _,_ in }
			precondition(!session.canBurn && session.model.captionDelivery != .burnedIn)
			session.model.includeCaptions = true
			session.kind = .audio
			session.model.captionDelivery = format == .subRip ? .subRip : .webVTT
			let jobs = try session.jobs()
			precondition(jobs.count == 2 && !session.canBurn)
			let sidecar = root.appendingPathComponent(jobs[1].name)
			try await jobs[1].render(sidecar) { _ in }
			let saved = try CaptionFileCodec.decode(data: Data(contentsOf: sidecar), format: format)
			precondition(saved.map(\.text) == selected.map(\.text) && saved.map(\.start) == selected.map(\.start))
			let source = MediaAssetRecord(name: "Workshop", originalPath: movie.path, duration: ProjectTime(length),
				naturalWidth: 640, naturalHeight: 360, frameRate: 25, hasAudio: true, sourceEdit: [], playbackMode: .nativePassthrough)
			let segments = edited.sourceRanges(in: span(1,4)).map { SourceSegment(sourceRange: ProjectTimeRange($0)) }
			var project = TrimatoProject(name: "Placement")
			project.media = [source]
			_ = try project.append(asset: source, segments: [SourceSegment(sourceRange: ProjectTimeRange(span(0,5)))])
			let controller = ProjectController(document: ProjectDocument(project: project), postAccessibilityNotification: { _,_,_ in })
			let undo = UndoManager()
			undo.groupsByEvent = false
			controller.installUndoManager(undo)
			let board = ClipPlacementCommandContext(controller: controller, editSelection: .asset(source.id), segments: segments)
			board.captionSession = captions
			precondition(captions.appendedCues(segments).isEmpty)
			captions.includeOnAppend = true
			undo.beginUndoGrouping()
			let clip = board.place(.append, onTrack: nil)
			undo.endUndoGrouping()
			guard let clip, let added = controller.project.captionTrack?.sortedCaptionCues else { throw ExportProblem("Append failed") }
			precondition(controller.project.startTime(of: clip) == t(5))
			precondition(added.map(\.text) == selected.map(\.text) && added.map(\.start) == selected.map { $0.start + t(5) })
			undo.undo()
			precondition(controller.project.timelineClip(id: clip) == nil && controller.project.captionTrack == nil)
			undo.redo()
			precondition(controller.project.timelineClip(id: clip) != nil && controller.project.captionTrack?.sortedCaptionCues == added)
			undo.beginUndoGrouping()
			let other = board.createTrackAndPlace(.append, kind: .audio, name: "Workshop sound")
			undo.endUndoGrouping()
			guard let other, let all = controller.project.captionTrack?.captionCues else { throw ExportProblem("Track append failed") }
			precondition(all.count == added.count * 2 && Set(all.map(\.id)).count == all.count)
			precondition(controller.project.startTime(of: other) == .zero)
			undo.undo()
			precondition(controller.project.captionTrack?.sortedCaptionCues == added)
			print("PASS placement, new audio track, Undo and Redo")
			let trackSession = ClipCaptionSession()
			let full = TimelineClip(assetID: source.id, name: "Whole", segments: [SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(length)))])
			let shorter = TimelineClip(assetID: source.id, name: "Shorter", segments: edited.sourceRanges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) })
			trackSession.prepareBoard([full], duration: full.duration)
			await trackSession.load(file)
			trackSession.trim(SilenceTimeMap([ProjectTimeRange(span(2,19))]))
			trackSession.prepareBoard([shorter], duration: shorter.duration)
			precondition(trackSession.cues.map(\.start) == after.map(\.start))
			trackSession.prepareBoard([full], duration: full.duration)
			precondition(trackSession.cues.map(\.start) == input.map(\.start))
			trackSession.prepareBoard([shorter], duration: shorter.duration)
			precondition(trackSession.cues.map(\.start) == after.map(\.start))
			let player = ProjectPlayerViewModel(announcementHandler: { _ in })
			player.setPreviewEditPoints([.init(time: t(2), hasVideo: false, hasAudio: true, clipName: "Audio")])
			player.setBoardCaptions(trackSession.cues)
			precondition(player.editPoints.first { $0.time == t(2) }?.captionText == after[1].text)
			player.setBoardCaptions([])
			precondition(player.editPoints.count == 1 && player.editPoints[0].clipName == "Audio")
			print("PASS track edits, restore, repeat, and coincident navigation points")
			let invalid = root.appendingPathComponent("invalid." + format.fileExtension)
			try Data("Invalid".utf8).write(to: invalid)
			await captions.load(invalid)
			precondition(captions.failure != nil && captions.cues == after)
			captions.remove()
			precondition(!captions.hasFile && captions.cues.isEmpty)
			let unchanged = try Data(contentsOf: file)
			precondition(original == unchanged)
			print("PASS", format, input.count, "captions, cut, navigation, restore, repeat, selection, sidecar, failed replacement, removal")
		}
		let guide = root.appendingPathComponent("Guide.vtt")
		try Data("WEBVTT\n\n00:00.000 --> 00:00.900\nBeginning\n\n00:01.000 --> 00:02.000\nSecond passage\n".utf8).write(to: guide)
		UserDefaults.standard.setVolatileDomain([AppPreferenceKey.timecodeFeedback: TimecodeFeedback.onDemand.rawValue],
			forName: UserDefaults.argumentDomain)
		for audioOnly in [true,false] {
			let input = root.appendingPathComponent(audioOnly ? "Sound.wav" : "Picture.mov")
			let args = audioOnly ? ["sine=frequency=440:duration=3","-c:a","pcm_s16le"] :
				["testsrc2=size=320x180:rate=30:duration=3","-c:v","prores_ks","-an"]
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i"] + args + [input.path])
			var spoken = [String]()
			let player = VideoPlayerViewModel(announcementHandler: { spoken.append($0) })
			player.player.isMuted = true
			player.scopeKeyboardCommands { true }
			player.load(url: input)
			for _ in 0..<2000 where player.isLoadingMedia { try await Task.sleep(for: .milliseconds(5)) }
			guard player.hasMedia else { throw ExportProblem("Could not load the clip") }
			await player.captions.load(guide)
			precondition(player.visibleCaptions.count == 2)
			for (key,label) in [(124,"Second passage"),(123,"Beginning")] {
				spoken.removeAll()
				let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
					windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key))!
				precondition(player.handleKeyEvent(event) == nil)
				for _ in 0..<500 where spoken.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
				guard spoken.count == 1, spoken[0].contains(label), !spoken[0].contains("seconds") else {
					throw ExportProblem("Navigation failed: \(spoken)")
				}
			}
			if audioOnly {
				let range = span(0.5,2)
				let selected = CaptionFileCodec.cues(player.visibleCaptions, within: ProjectTimeRange(range))
				let session = ExporterSession(.clip, origin: nil, name: "Spoken", urls: [:], formats: [.m4a], clipCaptions: selected)
				session.model.includeCaptions = true
				session.clip = { selection, progress in
					try await ClipExporter.export(asset: AVURLAsset(url: input), sourceRanges: [range], sourceContentType: nil,
						format: selection.format, to: selection.url, preserveSpatialAudio: false, progress: progress)
				}
				let jobs = try session.jobs()
				precondition(jobs.count == 2)
				for job in jobs { try await job.render(root.appendingPathComponent(job.name)) { _ in } }
				let info = try await FFmpegMediaProbe.inspect(url:root.appendingPathComponent(jobs[0].name))
				let data = try Data(contentsOf:root.appendingPathComponent(jobs[1].name))
				let saved = try CaptionFileCodec.decode(data:data, format:.webVTT)
				precondition(info.hasAudio && info.videoStream == nil)
				let file = try AVAudioFile(forReading: root.appendingPathComponent(jobs[0].name))
				let rate = file.processingFormat.sampleRate
				let decoded = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate * 2))!
				try file.read(into: decoded)
				guard Double(decoded.frameLength) == rate * 1.5 else {
					throw ExportProblem("Decoded \(decoded.frameLength) frames at \(rate) Hz for a 1.5 second selection.")
				}
				precondition(saved.first?.start == .zero && saved.last?.end == t(1.5))
				print("PASS M4A and WebVTT marked range")
			}
			player.closeMedia()
			precondition(player.visibleCaptions.isEmpty)
			print("PASS clip loading, Command+Right and Command+Left announcement requests, closing",input.lastPathComponent)
		}
		let spanning = CaptionCue(start:t(1),end:t(7),text:"One")
		let lost = CaptionCue(start:t(3),end:t(4),text:"Two")
		let cues = ClipCaptionMap(source:[spanning,lost]).project([span(0,2),span(5,8)])
		precondition(cues.count == 1 && cues[0].start == t(1) && cues[0].end == t(4))
		let ranges = [span(0,1.5),span(5,6.5)]
		let labels = [CaptionCue(start:t(0.5),end:t(2.5),text:"Across a cut")]
		for format in [ExportFormat.h264MP4,.compactMP4] {
			let file = root.appendingPathComponent(format.rawValue + ".mp4")
			let session = ExporterSession(.clip, origin: nil, name: "Sample", urls: [:], formats: [format], clipCaptions: labels)
			session.model.includeCaptions = true
			session.clip = { selection, progress in
				precondition(selection.captionDelivery == .burnedIn)
				try await ClipExporter.burnCaptions(labels, source: movie, ranges: ranges, selection: selection, progress: progress)
			}
			let jobs = try session.jobs()
			precondition(jobs.count == 1)
			try await jobs[0].render(file) { _ in }
			let result = try await FFmpegMediaProbe.inspect(url:file)
			guard let end = result.videoStream?.endSeconds, abs(end - 3) < 0.006, result.hasAudio else {
				throw ExportProblem("Wrong stream duration in \(file.lastPathComponent)")
			}
			print("PASS",format,end)
		}
		precondition(!NSApp.isActive && !NSApp.windows.contains(where: \.isVisible))
	}
}
