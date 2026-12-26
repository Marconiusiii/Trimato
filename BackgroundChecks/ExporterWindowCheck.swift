import AppKit
@testable import Trimato

@main struct ExporterWindowCheck {
	@MainActor static func main() async throws {
		precondition(NSApp == nil)
		let id = UUID()
		let segment = SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(seconds: 4)))
		func clip() -> TimelineClip {
			TimelineClip(assetID: id, name: "Source", segments: [segment], timelineStart: .zero)
		}
		var project = TrimatoProject(name: "Sample")
		let picture = TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: [clip()])
		let audio = TimelineTrack(name: "Voice", kind: .audio, role: .primaryAudio, clips: [clip()])
		let extra = TimelineTrack(name: "Voice", kind: .audio, role: .additional, clips: [clip()])
		project.tracks = [picture, audio, extra]
		let range = ProjectTimeRange(start: ProjectTime(seconds: 1), duration: ProjectTime(seconds: 2))
		let urls = [id: URL(fileURLWithPath: "/fixture.mov")]
		func session(_ track: UUID? = nil) -> ExporterSession {
			ExporterSession(.project, origin: nil, name: project.name, project: project, urls: urls,
				range: range, formats: ExportFormat.projectFormats, track: track)
		}
		for size in InterfaceTextSize.allCases {
			for total in [0, 1, 6, 7, 18, 43, 200] {
				let first = ExportPage(total: total, page: 0, textSize: size)
				var indices: [Int] = []
				for index in 0..<first.count {
					let page = ExportPage(total: total, page: index, textSize: size)
					precondition(page.index == index && page.rows.count <= Int(6 / size.scale))
					indices.append(contentsOf: page.rows)
				}
				precondition(indices == Array(0..<total))
				precondition(ExportPage(total: total, page: 500, textSize: size).index == first.count - 1)
			}
		}
		var large = project
		large.tracks = (0..<43).map { TimelineTrack(name: "Track \($0)", kind: .audio, clips: [clip()]) }
		let batch = ExporterSession(.project, origin: nil, name: "Batch", project: large, urls: urls, formats: [.wav])
		precondition(ExporterTab.available(in: batch) == [.audio])
		batch.delivery = .tracks
		precondition(ExporterTab.available(in: batch) == [.tracks, .audio])
		batch.chosen = [large.tracks[0].id, large.tracks[42].id]
		precondition(Set(batch.outputs.compactMap(\.trackID)) == batch.chosen)
		print("PASS pagination through 200 items at all text sizes and selections across pages")
		let export = session()
		precondition(export.duration == 2 && export.outputs == [.movie])
		export.useMarks = false
		precondition(export.duration == 4)
		export.kind = .audio
		precondition(ExporterTab.available(in: export) == [.audio])
		export.delivery = .both
		precondition(export.model.audioOnly && export.outputs.count == 3)
		export.kind = .separate
		precondition(ExporterTab.available(in: export) == [.tracks, .video, .audio])
		export.audioFormat = .wav
		let names = try export.jobs().map(\.name)
		precondition(Set(names) == ["Sample - Picture.mp4", "Sample - Voice.wav", "Sample - Voice 2.wav"])
		export.chosen = []
		precondition(ExporterTab.available(in: export) == [.tracks])
		do { _ = try export.jobs(); fatalError("Allowed empty export") } catch {}
		let single = session(extra.id)
		precondition(single.outputs == [.audio(extra.id)] && single.model.selectedFormat == .m4a)
		let silent = session(picture.id)
		precondition(silent.outputs == [.video(picture.id)] && silent.sound == nil)
		silent.name = "A/B.mp4"
		silent.delivery = .full
		let job = try silent.jobs().first
		precondition(job?.name == "A-B.mp4")
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: root) }
		var captions = TimelineTrack(name: "Captions", kind: .captions)
		captions.captionCues = [CaptionCue(start: .zero, end: ProjectTime(seconds: 2), text: "First", isDraft: false),
			CaptionCue(start: ProjectTime(seconds: 3.2), end: ProjectTime(seconds: 4), text: "Last", isDraft: false)]
		project.tracks.append(captions)
		let text = ExporterSession(.captions, origin: nil, name: "Words", project: project, urls: urls, range: range)
		for type in ExportTextFormat.allCases {
			text.textFormat = type
			let jobs = try text.jobs()
			let url = root.appendingPathComponent(jobs[0].name)
			try await jobs[0].render(url) { _ in }
			let result = try String(contentsOf: url, encoding: .utf8)
			precondition(result.contains("First") && !result.contains("Last"))
			if type == .webVTT { precondition(result.contains("00:00:00.000 --> 00:00:01.000")) }
		}
		let movie = session()
		movie.model.includeCaptions = true
		precondition(ExporterTab.available(in: movie).contains(.companions))
		movie.kind = .video
		movie.delivery = .both
		let burned = try movie.jobs()
		precondition(burned.count == 2)
		movie.delivery = .tracks
		let sidecar = try movie.jobs()
		precondition(sidecar.map(\.name) == ["Sample - Picture.mp4", "Sample.vtt"])
		let clip = ExporterSession(.clip, origin: nil, name: "Audio", urls: urls, formats: [.original, .wav, .m4a])
		clip.originalExtension = "aif"
		clip.clip = { _, _ in }
		let original = try clip.jobs()
		precondition(clip.kind == .audio && original.first?.name == "Audio.aif")
		precondition(clip.model.availableFormats == [.original, .wav, .m4a])
		print("PASS caption timing, sidecar delivery, original audio")
		precondition(NSApp == nil)
		print("PASS output choices, track preselection, duplicate names and marked duration")
	}
}
