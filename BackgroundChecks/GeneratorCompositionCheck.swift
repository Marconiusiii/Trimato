import AppKit
import AVFoundation
@testable import Trimato

// Use the app's bundled encoders, actual preview composition, frame exporter and movie exporter.
@main @MainActor
struct GeneratorCompositionCheck {
	static let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
	static let assets = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
	static func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
	static func t(_ seconds: Double) -> ProjectTime { ProjectTime(seconds: seconds) }
	static func definition(_ kind: GeneratorKind, _ seconds: Double, _ template: TextTemplate = .centerTitle) -> GeneratorDefinition {
		var d = GeneratorDefinition()
		d.kind = kind
		d.width = 640
		d.height = 360
		d.frameRate = 30
		d.duration = t(seconds)
		d.color = .red
		d.secondColor = .blue
		d.direction = .leftToRight
		if kind == .text {
			d.textSettings.apply(template)
			d.textSettings.background = .transparent
			d.textSettings.text = "Ocean light"
			d.textSettings.secondaryText = "Field notes"
		}
		return d
	}

	static func write(_ image: CGImage, _ name: String) throws {
		let rep = NSBitmapImageRep(cgImage: image)
		try rep.representation(using: .png, properties: [:])!.write(to: file(name + ".png"))
	}

	@MainActor struct Scene {
		var project = TrimatoProject(name: "Generator audit")
		var urls: [UUID: URL] = [:]
		var rate: Double
		init(_ rate: Double = 30) {
			self.rate = rate
			project.format = ProjectFormat(mode: .custom, width: 640, height: 360, frameRate: rate)
		}
		@discardableResult
		mutating func source(_ url: URL, _ length: Double, audio: Bool = true) async throws -> UUID {
			let av = AVURLAsset(url: url)
			let video = try await av.loadTracks(withMediaType: .video).first!
			let (size, fps) = try await video.load(.naturalSize, .nominalFrameRate)
			var a = GeneratorCompositionCheck.definition(.black, length).assetRecord()
			a.generator = nil
			a.name = url.lastPathComponent
			a.originalPath = url.path
			a.naturalWidth = Int(size.width)
			a.naturalHeight = Int(size.height)
			a.frameRate = Double(fps)
			a.hasAudio = audio
			urls[a.id] = url
			project.media.append(a)
			return try project.append(asset: a)
		}
		@discardableResult
		mutating func add(_ d: GeneratorDefinition, _ track: UUID? = nil, trim: Bool = false) throws -> UUID {
			let a = d.assetRecord()
			project.media.append(a)
			if let track {
				let seg = SourceSegment(sourceRange: ProjectTimeRange(start: t(0.5), duration: t(1)))
				return try project.append(asset: a, segments: trim ? [seg] : nil, toTrack: track)
			}
			return try project.append(asset: a)
		}
		mutating func overlay(_ d: GeneratorDefinition) throws {
			let id = project.createTrack(kind: .video)
			try add(d, id)
		}
		mutating func caption(_ duration: Double) throws {
			try project.addCaptionCues([CaptionCue(start: t(0.2), end: t(duration - 0.2), text: "Caption check")])
		}
		@MainActor func render(_ name: String, _ format: ExportFormat = .h264MP4, samples: [Double] = [], hdr: Bool = false, settings: VideoExportSettings = .automatic) async throws {
			print("RENDER", name, format.rawValue)
			let url = file(name + "." + format.fileExtension)
			try await ProjectExporter.export(project: project, mediaURLs: urls, format: format, to: url,
				audioMode: .highQualityStereo, video: settings, progress: { _ in }, preserveHDR: hdr, nativeStallLimit: .seconds(30))
			if !samples.isEmpty {
				let preview = try await ProjectCompositionBuilder.build(project: project, mediaURLs: urls, preserveHDR: hdr, audioMode: .highQualityStereo)
				let im = AVAssetImageGenerator(asset: preview.playbackAsset)
				im.videoComposition = preview.playbackVideoComposition
				im.requestedTimeToleranceBefore = .zero
				im.requestedTimeToleranceAfter = .zero
				for (i, seconds) in samples.enumerated() {
					let frame = try await im.image(at: t(seconds).cmTime).image
					try write(frame, "\(name)-preview-\(i)")
					let png = try await ProjectFrameExporter.png(project: project, mediaURLs: urls, at: t(seconds), captions: true)
					try png.write(to: file("\(name)-still-\(i).png"))
				}
			}
			print("DONE", name)
		}
	}

	static func main() async throws {
		NSApplication.shared.setActivationPolicy(.prohibited)
		setbuf(stdout, nil)
		guard try GeneratorRenderer.cacheURL(for: definition(.black, 1)).path.hasPrefix(folder.path + "/") else {
			throw ExportProblem("Refusing to use a shared generator cache")
		}
		let zoom = assets.appendingPathComponent("testing/Caption Testing/Festive Folding Trimmed.mp4")
		let pattern = file("pattern.mov")
		func run(_ label: String, _ body: () async throws -> Void) async {
			if CommandLine.arguments.count > 3 && !CommandLine.arguments.dropFirst(3).contains(label) { return }
			do { try await body() } catch { print("ERROR", label, error) }
		}
		let times = (0..<8).map { Double($0) + 0.5 }
		for (i, template) in TextTemplate.allCases.enumerated() {
			let d = definition(.text, 1, template)
			try write(TextGeneratorRenderer.image(d), "mask-\(i)")
			print("TEMPLATE", i, template.rawValue)
		}
		for (label, url) in [("zoom", zoom), ("sdr", pattern)] {
			await run(label) {
				var scene = Scene()
				try await scene.source(url, 8)
				try await scene.render(label + "-clean", samples: times)
				let id = scene.project.createTrack(kind: .video)
				for template in TextTemplate.allCases { try scene.add(definition(.text, 1, template), id) }
				try await scene.render(label + "-titles", samples: times)
			}
		}
		await run("fills") {
			var scene = Scene()
			for kind in [GeneratorKind.black, .solidColor, .gradient, .text] {
				var d = definition(kind, 1)
				if kind == .text { d.textSettings.background = .black }
				try scene.add(d)
			}
			let silence = definition(.silence, 4)
			let id = scene.project.createTrack(kind: .audio)
			try scene.add(silence, id)
			try FileManager.default.copyItem(at: await GeneratorRenderer.ensure(silence), to: file("silence.wav"))
			try await scene.render("fills", samples: Array(times.prefix(4)))
		}
		for format in [ExportFormat.h264MP4, .compactMP4, .hevcMP4, .h264QuickTime, .hevcMovie, .proRes422LT, .proRes422, .proRes422HQ, .proRes4444] {
			await run("controls") {
				var s = Scene()
				try await s.source(pattern, 2)
				try await s.render("plain-" + format.rawValue, format)
				if format.isHEVC || format == .h264MP4 || format == .h264QuickTime {
					var custom = VideoExportSettings.automatic
					custom.quality = .high
					try s.overlay(definition(.text, 2))
					try await s.render("high-" + format.rawValue, format, settings: custom)
					try s.caption(2)
					try await s.render("highBurn-" + format.rawValue, format, settings: custom)
				}
			}
			await run("isolate") {
				if format.isProRes || format.isHEVC || [.h264MP4, .compactMP4, .h264QuickTime].contains(format) {
					var plain = Scene()
					try await plain.source(zoom, 2)
					try plain.caption(2)
					try await plain.render("caption-" + format.rawValue, format)
					var control = Scene()
					try await control.source(pattern, 2)
					try control.overlay(definition(.text, 2))
					try await control.render("control-" + format.rawValue, format)
					try control.caption(2)
					try await control.render("both-" + format.rawValue, format)
				}
			}
			await run("reference") {
				var scene = Scene()
				try await scene.source(zoom, 2)
				try await scene.render("base-" + format.rawValue, format)
				if format.rawValue.hasPrefix("proRes") || format == .h264MP4 {
					try scene.overlay(definition(.text, 2))
					try await scene.render("only-" + format.rawValue, format)
				}
			}
			await run(format.rawValue) {
				var scene = Scene()
				try await scene.source(zoom, 2)
				try scene.overlay(definition(.text, 2))
				try scene.caption(2)
				try await scene.render("burn-" + format.rawValue, format, samples: format == .h264MP4 ? [0.5] : [])
			}
		}
		await run("stack") {
			var scene = Scene()
			let first = try await scene.source(pattern, 1)
			try await scene.source(zoom, 1)
			try scene.project.setClipEffects(id: first, audio: nil, filters: [ClipFilter(kind: .blackAndWhite)])
			try await scene.render("stack-clean", samples: [0.5, 1.5])
			var d = definition(.text, 2)
			d.textSettings.panelEnabled = true
			d.textSettings.panelOpacity = 60
			d.textSettings.color = TextGeneratorColor(choice: .custom, customHex: "40A0E0")
			d.textSettings.shadowEnabled = true
			try write(TextGeneratorRenderer.image(d), "custom")
			try scene.overlay(d)
			try scene.overlay(definition(.text, 2, .nameAndRole))
			try await scene.render("stack", samples: [0.5, 1.5])
		}
		for type in [VideoTransitionType.fade, .crossDissolve, .wipeLeft] {
			await run(type.rawValue) {
				var scene = Scene()
				try await scene.source(pattern, 2)
				let track = scene.project.createTrack(kind: .video)
				if type == .fade {
					let a = try scene.add(definition(.text, 2), track)
					try scene.project.addTransition(TimelineTransition(trackID: track, edge: .intro, kind: .video(.fade), duration: t(0.5), trailingClipID: a))
					try scene.project.addTransition(TimelineTransition(trackID: track, edge: .outro, kind: .video(.fade), duration: t(0.5), leadingClipID: a))
				} else {
					let a = try scene.add(definition(.text, 2, .lowerLeft), track, trim: true)
					let b = try scene.add(definition(.text, 2, .lowerRight), track, trim: true)
					try scene.project.addTransition(TimelineTransition(trackID: track, edge: .between, kind: .video(type), duration: t(1), leadingClipID: a, trailingClipID: b))
				}
				try await scene.render(type.rawValue, samples: [0.2, 1, 1.8])
			}
		}
		for mode in ImageAppearance.Blend.allCases {
			await run(mode.rawValue) {
				var scene = Scene()
				try await scene.source(zoom, 2)
				var a = definition(.black, 2).assetRecord()
				a.generator = nil
				a.image = ImageAppearance()
				a.image?.imageTransparent = true
				a.image?.blend = mode
				a.originalPath = file("badge.png").path
				scene.urls[a.id] = file("badge.png")
				scene.project.media.append(a)
				let track = scene.project.createTrack(kind: .video)
				try scene.project.append(asset: a, toTrack: track)
				try await scene.render(mode.rawValue + "-clean", samples: [0.5])
				try scene.overlay(definition(.text, 2))
				try scene.caption(2)
				try await scene.render(mode.rawValue + "-burn", samples: [0.5])
			}
		}
		await run("true60") {
			var scene = Scene(60)
			try await scene.source(file("true60.mov"), 1, audio: false)
			try await scene.render("hdrExact60-clean", .hevcMP4, samples: [0.5], hdr: true)
			try scene.overlay(definition(.text, 1))
			try scene.caption(1)
			try await scene.render("hdrExact60-burn", .hevcMP4, samples: [0.5], hdr: true)
		}
		await run("cuts") {
			var scene = Scene()
			try await scene.source(pattern, 1)
			try await scene.source(zoom, 1)
			try await scene.render("cuts-clean", samples: [0.5, 1.5])
			try scene.overlay(definition(.text, 2, .titleAndSubtitle))
			try scene.caption(2)
			try await scene.render("cuts", samples: [0.5, 1.5])
		}
		await run("timed") {
			var scene = Scene()
			try await scene.source(pattern, 2)
			try scene.overlay(definition(.text, 1))
			let index = scene.project.tracks.firstIndex { $0.kind == .video && $0.role == .additional }!
			scene.project.tracks[index].clips[0].timelineStart = t(0.5)
			try await scene.render("timed", samples: [0.3, 1, 1.7])
		}
		await run("fillOverlay") {
			var scene = Scene()
			try await scene.source(zoom, 4)
			let id = scene.project.createTrack(kind: .video)
			for kind in [GeneratorKind.black, .solidColor, .gradient, .text] {
				var d = definition(kind, 1)
				if kind == .text { d.textSettings.background = .black }
				try scene.add(d, id)
			}
			try await scene.render("fillOverlay", samples: Array(times.prefix(4)))
		}
		for fps in [30, 60, 120] {
			await run("hdr\(fps)") {
				var scene = Scene(Double(fps))
				try await scene.source(assets.appendingPathComponent("test_videos/4K_\(fps)fps." + (fps == 60 ? "mov" : "MOV")), 1, audio: false)
				try await scene.render("hdr\(fps)-clean", .hevcMP4, samples: [0.5], hdr: true)
				try scene.overlay(definition(.text, 1))
				try scene.caption(1)
				try await scene.render("hdr\(fps)-burn", .hevcMP4, samples: [0.5], hdr: true)
			}
		}
		guard !NSApp.isActive else { throw ExportProblem("Unexpected activation") }
	}
}
