import AppKit
import AVFoundation
@testable import Trimato

@main struct ProjectTrackExportCheck {
	@MainActor static func main() async {
		setbuf(stdout, nil)
		precondition(NSApp == nil)
		do {
			let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: root) }
			try await run(root)
			precondition(NSApp == nil)
		} catch { print("FAIL", error); exit(1) }
	}

	@MainActor static func run(_ root: URL) async throws {
		let input = root.appendingPathComponent("red.mov")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"color=red:size=320x180:rate=30:duration=3","-f","lavfi","-i","sine=frequency=550:sample_rate=48000:duration=3",
			"-c:v","prores_ks","-profile:v","2","-c:a","pcm_s16le",input.path])
		let record = MediaAssetRecord(name: "Fixture", originalPath: input.path, duration: ProjectTime(seconds: 3),
			naturalWidth: 320, naturalHeight: 180, frameRate: 30, hasAudio: true, sourceEdit: [], playbackMode: .nativePassthrough)
		var project = TrimatoProject(name: "Tracks")
		project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 30)
		project.media = [record]
		func clip(_ start: Double, _ length: Double) -> TimelineClip {
			let segment = SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(seconds: length)))
			return TimelineClip(assetID: record.id, name: "Fixture", segments: [segment], timelineStart: ProjectTime(seconds: start))
		}
		let picture = TimelineTrack(name: "Overlay", kind: .video, role: .additional, clips: [clip(1, 1)])
		var sound = TimelineTrack(name: "Voice", kind: .audio, role: .additional, clips: [clip(1, 1)])
		sound.isMuted = true
		sound.mix.volumeDB = -6
		project.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: [clip(0, 3)]),
			picture, TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: [clip(0, 3)]), sound]
		let original = project
		let marks = ProjectTimeRange(start: ProjectTime(seconds: 0.5), duration: ProjectTime(seconds: 2))
		let gap = ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 0.5))
		for range in [nil, marks, gap] {
			for output in [ProjectTrackExport.audio(sound.id), .video(picture.id), .video(nil), .audio(nil)] {
				let format: ExportFormat = output.isAudio ? .wav : .h264MP4
				let url = root.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
				print("Checking", output, range?.duration.seconds ?? 3)
				try await ProjectExporter.export(project: project, mediaURLs: [record.id: input], timeRange: range,
					format: format, to: url, progress: { _ in }, output: output)
				let asset = AVURLAsset(url: url)
				let audio = try await asset.loadTracks(withMediaType: .audio)
				let video = try await asset.loadTracks(withMediaType: .video)
				let seconds = try await asset.load(.duration).seconds
				print("Duration", seconds, "audio", audio.count, "video", video.count)
				guard abs(seconds - (range?.duration.seconds ?? 3)) < 0.05,
					audio.count == (output.isAudio ? 1 : 0), video.count == (output.isAudio ? 0 : 1) else {
					throw ExportProblem("Wrong streams or duration")
				}
				let raw = root.appendingPathComponent(UUID().uuidString)
				let args = output.isAudio ? ["-ac","1","-ar","48000","-f","s16le"] : ["-vf","scale=1:1,fps=30","-pix_fmt","rgb24","-f","rawvideo"]
				_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",url.path] + args + [raw.path])
				let data = try Data(contentsOf: raw)
				for t in [0.2, seconds / 2, seconds - 0.2] {
					let active = output.trackID == nil || (range != gap && t == seconds / 2)
					let index = Int((t * (output.isAudio ? 48000 : 30)).rounded()) * (output.isAudio ? 2 : 3)
					guard data.count > index + (output.isAudio ? 4799 : 0) else { throw ExportProblem("Truncated stream") }
					let value = output.isAudio ? data[index..<index+4800].withUnsafeBytes { bytes in
						bytes.bindMemory(to: Int16.self).map { abs(Int($0)) }.max()!
					} : Int(data[index])
					if active && output.isAudio {
						let expected = output.trackID == nil ? 4095 : 2052
						guard abs(value - expected) < 20 else { throw ExportProblem("Track level or mix mute changed") }
					}
					guard active ? value > 100 : value < 10 else { throw ExportProblem("Incorrect gap or active signal") }
				}
				precondition(project == original)
			}
		}
		// A recorder track can have a lower sample rate than the rest of the project.
		let voice = root.appendingPathComponent("voice.wav")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-f","lavfi","-i",
			"sine=frequency=400:sample_rate=16000:duration=1","-c:a","pcm_s24le",voice.path])
		let recording = MediaAssetRecord(name: "Voice", originalPath: voice.path, duration: ProjectTime(seconds: 1),
			naturalWidth: 0, naturalHeight: 0, frameRate: 0, hasAudio: true, sourceEdit: [], playbackMode: .nativePassthrough)
		var isolated = project
		isolated.media.append(recording)
		var spoken = clip(0, 1)
		spoken.assetID = recording.id
		spoken.filters = [ClipFilter(kind: .reverb)]
		isolated.tracks[3].clips = [spoken]
		let aac = root.appendingPathComponent("voice.m4a")
		try await ProjectExporter.export(project: isolated, mediaURLs: [record.id: input, recording.id: voice],
			format: .m4a, to: aac, progress: { _ in }, output: .audio(sound.id))
		let decoded = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-i",aac.path,"-ac","1","-ar","16000","-f","s16le","-"]).standardOutput
		let samples = decoded.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
		let duration = try await AVURLAsset(url: aac).load(.duration).seconds
		precondition(abs(duration - 3) < 1.0 / 16000)
		// Some decoders return the last AAC packet including its silent padding.
		precondition((48000..<(48000 + 1024)).contains(samples.count))
		precondition(samples[2000..<14000].contains { abs(Int($0)) > 100 })
		precondition(samples[18000...].allSatisfy { abs(Int($0)) < 10 })
		print("PASS 16 kHz mono recording with reverb, automatic AAC and trailing silence")
		let alpha = root.appendingPathComponent("overlay.mov")
		let log = root.appendingPathComponent("check.txt")
		let report = ExportReport(project: project, format: .proRes4444, audio: .highQualityStereo,
			range: nil, destination: alpha, captions: .none, descriptions: false, chapters: false, file: log)
		do {
			try await ExportReport.$current.withValue(report) {
				try await ProjectExporter.export(project: project, mediaURLs: [record.id: input],
					format: .proRes4444, to: alpha, progress: { _ in }, output: .video(picture.id))
			}
			report.finish(.completed)
		} catch {
			report.finish(.failed)
			try await Task.sleep(for: .milliseconds(150))
			print(try String(contentsOf: log, encoding: .utf8).suffix(1250))
			throw error
		}
		let mask = root.appendingPathComponent("alpha.raw")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",alpha.path,
			"-vf","alphaextract,scale=1:1,fps=30","-pix_fmt","gray","-f","rawvideo",mask.path])
		let pixels = try Data(contentsOf: mask)
		guard pixels.count >= 89 else { throw ExportProblem("Short alpha") }
		print("Opacity", pixels[8], pixels[45], pixels[80])
		guard pixels[8] < 10, pixels[45] > 245, pixels[80] < 10 else { throw ExportProblem("Expected transparent gaps") }
		var spaced = project
		spaced.tracks[1].clips = [clip(0, 1), clip(7, 1)]
		let spacedURL = root.appendingPathComponent("spaced.mov")
		try await ProjectExporter.export(project: spaced, mediaURLs: [record.id: input],
			format: .proRes4444, to: spacedURL, progress: { _ in }, output: .video(picture.id))
		let longMask = root.appendingPathComponent("long.raw")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-i",spacedURL.path,
			"-vf","alphaextract,scale=1:1,fps=30","-pix_fmt","gray","-f","rawvideo",longMask.path])
		let sequence = try Data(contentsOf: longMask)
		guard sequence.count == 240, sequence.prefix(30).allSatisfy({ $0 > 245 }),
			sequence[30..<210].allSatisfy({ $0 < 10 }), sequence.suffix(30).allSatisfy({ $0 > 245 })
			else { throw ExportProblem("Internal gap timing changed") }
		print("PASS separate files, track gain, full mix mute, marked ranges and 180 transparent gap frames")
	}
}
