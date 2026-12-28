import AVFoundation
import QuartzCore
@testable import Trimato

extension CaptionImportCheck {
	static func same(_ a: CaptionCue, _ b: CaptionCue) -> Bool {
		// SRT and VTT carry integer milliseconds, not the project's fractional ticks.
		(a.start.seconds * 1000).rounded() == (b.start.seconds * 1000).rounded() &&
			(a.end.seconds * 1000).rounded() == (b.end.seconds * 1000).rounded() && a.text == b.text &&
			a.identifier == b.identifier && a.webVTTSettings == b.webVTTSettings
	}

	static func roundTrip(_ project: TrimatoProject, _ root: URL) async throws {
		let manifest = try ProjectDocument.manifestData(for: project)
		let url = root.appendingPathComponent("manifest.json")
		try manifest.write(to: url)
		let reopened = try JSONDecoder().decode(TrimatoProject.self, from: Data(contentsOf: url))
		precondition(reopened.captionTrack == project.captionTrack)
		let cues = reopened.captionTrack!.sortedCaptionCues
		let center = cues[cues.count / 2]
		let marked = ProjectTimeRange(start: center.start + time(0.001), duration: time(10))
		for range in [nil, marked] {
			for format in [ExportTextFormat.webVTT, .subRip] {
				let session = ExporterSession(.captions, origin: nil, name: range == nil ? "Full" : "Range",
					project: reopened, urls: [:], range: range)
				session.textFormat = format
				let job = try session.jobs()[0]
				let destination = root.appendingPathComponent(job.name)
				try await job.render(destination) { _ in }
				var expected = [CaptionCue]()
				for var cue in cues {
					if let range {
						guard cue.end > range.start && cue.start < range.end else { continue }
						cue.start = max(.zero, cue.start - range.start)
						cue.end = min(range.duration, cue.end - range.start)
					}
					if format == .subRip { cue.identifier = nil; cue.webVTTSettings = nil }
					expected.append(cue)
				}
				let actual = try await ProjectImportCoordinator.importCaptionCues(at: destination)
				guard actual.count == expected.count && zip(expected, actual).allSatisfy({ same($0, $1) }) else {
					throw ExportProblem("Caption contents changed in \(job.name)")
				}
				var repeated = actual
				for _ in 0..<3 {
					let type = format == .subRip ? CaptionFileFormat.subRip : .webVTT
					repeated = try CaptionFileCodec.decode(data: CaptionFileCodec.encode(repeated, format: type), format: type)
				}
				guard repeated.count == expected.count && zip(expected, repeated).allSatisfy({ same($0, $1) }) else {
					throw ExportProblem("Repeated caption export changed timing or text.")
				}
				print("PASS", job.name, actual.count, "timings and texts including three repeat cycles")
			}
		}
	}

	// Render short paired clips to compare actual pixels and audio without playing the recording.
	static func render(_ project: TrimatoProject, _ source: URL, _ root: URL) async throws {
		let cues = project.captionTrack!.sortedCaptionCues
		for target in [0.0, 3600.0, project.nonCaptionDuration.seconds - 45] {
			guard let cue = cues.first(where: { $0.start.seconds >= target && $0.duration.seconds >= 1.2 }) else { continue }
			let start = max(0, cue.start.seconds - 0.4)
			let range = ProjectTimeRange(start: time(start), duration: time(min(3, project.nonCaptionDuration.seconds - start)))
			for captioned in [false, true] {
				var movie = project
				// Limit overlay memory for long recordings, retaining the actual project timebase.
				for index in movie.tracks.indices where movie.tracks[index].kind == .captions {
					movie.tracks[index].captionCues.removeAll { !captioned || $0.end <= range.start || $0.start >= range.end }
				}
				let name = "\(Int(target))-\(captioned ? "captioned" : "plain").mp4"
				try await ProjectExporter.export(project: movie, mediaURLs: [movie.media[0].id: source],
					timeRange: range, to: root.appendingPathComponent(name), progress: { _ in }, nativeStallLimit: .seconds(35))
				print("Rendered", name, "from", start, "cue", cue.start.seconds, cue.end.seconds)
			}
		}
	}

	static func shortMovie(_ project: TrimatoProject, _ source: URL, _ root: URL) async throws {
		print("Support", URL.applicationSupportDirectory.path)
		let controller = testController(project)
		_ = try controller.addCaptionCue(start: time(1), end: time(3), text: "Test caption")
		controller.finalizeCaptions()
		let urls = [project.media[0].id: source]
		for format in [ExportFormat.h264MP4, .compactMP4] {
			for include in [false, true] {
				let name = "\(format)-\(include ? "captioned" : "plain")"
				let output = root.appendingPathComponent(name + ".mp4")
				if URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(root.deletingLastPathComponent().resolvingSymlinksInPath().path + "/") {
					let session = ExporterSession(.project, origin: nil, name: name, project: controller.project, urls: urls, formats: [format, .m4a])
					session.model.includeCaptions = include
					session.model.captionDelivery = .burnedIn
					let job = try session.jobs()[0]
					try await job.render(output) { _ in }
					print("Exporter job", job.name)
				} else {
					try await ProjectExporter.export(project: include ? controller.project : project, mediaURLs: urls,
						format: format, to: output, progress: { _ in })
					print("Project renderer", name)
				}
			}
		}

		if let comparison = ProcessInfo.processInfo.environment["TRIMATO_TEST_SECOND_VIDEO"] {
			let secondURL = URL(fileURLWithPath: comparison)
			var mixed = project
			let asset = MediaAssetRecord(name: "Second", originalPath: secondURL.path, duration: time(4),
				naturalWidth: 640, naturalHeight: 360, frameRate: 25, hasAudio: true, sourceEdit: [],
				playbackMode: .nativePassthrough)
			mixed.media.append(asset)
			let part = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: time(4)))
			mixed.primaryTimeline.append(TimelineClip(assetID: asset.id, name: asset.name, segments: [part]))
			mixed.synchronizeLegacyTimelineToTracks()
			for include in [false, true] {
				if include { try mixed.addCaptionCues([CaptionCue(start: time(2), end: time(6), text: "Across a cut")]) }
				let name = include ? "mixed-captioned.mp4" : "mixed-plain.mp4"
				try await ProjectExporter.export(project: mixed, mediaURLs: [project.media[0].id: source, asset.id: secondURL],
					to: root.appendingPathComponent(name), progress: { _ in })
				print("Mixed export", name)
			}
		}
		// Compare native source and project compositions with and without overlay artwork.
		let urlAsset = AVURLAsset(url: source)
		let built = try await ProjectCompositionBuilder.build(project: project, mediaURLs: urls, purpose: .finalExport)
		for mode in ["video", "layer", "flipped", "sourceText", "projectLayer", "projectText", "projectAutomatic", "projectColors", "projectMetadata", "projectBackground", "sourceColors", "projectAutomaticText"] {
			let isProject = mode.hasPrefix("project")
			let asset: AVAsset = isProject ? built.composition : urlAsset
			let composition = isProject && mode != "projectAutomatic" ? built.videoComposition!.mutableCopy() as! AVMutableVideoComposition
				: AVMutableVideoComposition(propertiesOf: asset)
			switch mode {
			case "projectColors", "projectAutomaticText":
				composition.colorPrimaries = nil
				composition.colorTransferFunction = nil
				composition.colorYCbCrMatrix = nil
			case "projectMetadata":
				composition.perFrameHDRDisplayMetadataPolicy = .generate
			case "projectBackground":
				composition.instructions = composition.instructions.map {
					let copy = ($0 as! AVVideoCompositionInstruction).mutableCopy() as! AVMutableVideoCompositionInstruction
					copy.backgroundColor = nil
					return copy
				}
			case "sourceColors": VideoColorPolicy.sdr.apply(to: composition)
			default: break
			}
			let parent = CALayer()
			parent.frame = CGRect(origin: .zero, size: composition.renderSize)
			parent.isGeometryFlipped = mode == "flipped"
			let video = CALayer()
			video.frame = parent.bounds
			parent.addSublayer(video)
			if mode.hasSuffix("Text") {
				let offset = isProject ? ProjectTime.zero : project.primaryTimeline[0].segments[0].sourceRange.start
				let cue = CaptionCue(start: offset + time(1), end: offset + time(3), text: "Test caption")
				try await CaptionOverlayRenderer.apply(cues: [cue], to: composition, trackID: asset.findUnusedTrackID(), renderSize: composition.renderSize,
					duration: isProject ? project.duration : project.media[0].duration)
			} else if mode != "video" {
				composition.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
			}
			let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality)!
			session.videoComposition = composition
			session.timeRange = isProject ? CMTimeRange(start: .zero, duration: project.duration.cmTime) : project.primaryTimeline[0].segments[0].sourceRange.cmTimeRange
			session.outputURL = root.appendingPathComponent("reference-\(mode).mp4")
			session.outputFileType = .mp4
			await session.export()
			print("Reference", mode, session.status.rawValue, session.error?.localizedDescription ?? "")
		}
	}
}
