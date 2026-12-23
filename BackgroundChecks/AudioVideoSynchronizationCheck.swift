import AppKit
import AVFoundation
@testable import Trimato

/// File-only synchronization checks. A picture flash and tone begin together
/// inside each second. The source audio track itself starts 80 ms late.
@main struct AudioVideoSynchronizationCheck {
	enum Failure: Error { case mismatch(String) }

	@MainActor static func main() async {
		precondition(NSApp == nil)
		setbuf(stdout, nil)
		do {
			let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
			defer { try? FileManager.default.removeItem(at: root) }
			for rate in [48000, 44100, 32000, 96000] {
				try await checkGap(rate: rate)
				try await check(root: root, rate: rate)
			}
			try await mixedRates(root)
			precondition(NSApp == nil)
		} catch {
			print("FAIL: \(error)")
			exit(1)
		}
	}

	@MainActor static func mixedRates(_ root: URL) async throws {
		var project = TrimatoProject(name: "Mixed rates")
		project.format = ProjectFormat(mode: .custom, width: 160, height: 96, frameRate: 30)
		var urls = [UUID: URL]()
		var picture = [TimelineClip]()
		var sound = [TimelineClip]()
		for (index, rate) in [32000, 44100, 48000, 96000].enumerated() {
			let url = root.appendingPathComponent("source-\(rate).mov")
			let part = SourceSegment(sourceRange: .init(start: .zero, duration: ProjectTime(seconds: 1)))
			let record = MediaAssetRecord(name: "Mixed", originalPath: url.path, duration: ProjectTime(seconds: 3),
				naturalWidth: 160, naturalHeight: 96, frameRate: 30, hasAudio: true, sourceEdit: [part], playbackMode: .nativePassthrough)
			project.media.append(record)
			urls[record.id] = url
			func clip() -> TimelineClip {
				TimelineClip(assetID: record.id, name: "Mixed", segments: [part], timelineStart: ProjectTime(seconds: Double(index)))
			}
			picture.append(clip())
			var audio = clip()
			audio.filters = [ClipFilter(kind: .evenVolume)]
			sound.append(audio)
		}
		project.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: picture),
			TimelineTrack(name: "Sound", kind: .audio, role: .primaryAudio, clips: sound)]
		let expected = [0.4, 1.4, 2.4, 3.4]
		try await checkProject(project, urls: urls, expected: expected, fps: 30, root: root, label: "mixed")
	}

	static func checkGap(rate: Int) async throws {
		let input = "aevalsrc='if(gte(t,1),0.5,0)':s=\(rate):d=2,asetpts='PTS+gte(T,0.5)*0.04/TB'"
		let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-nostdin","-f","lavfi","-i",input,"-af",AudioProcessingFormat.alignedInput,
			"-f","f32le","-"
		]).standardOutput
		let first = data.withUnsafeBytes { bytes in
			stride(from: 0, to: bytes.count, by: 4).first {
				bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) > 0.25
			}
		}
		try compare("40 ms gap \(rate)", [Double(first ?? 0) / 4 / Double(rate)], [1.04], tolerance: 1 / Double(rate))
	}

	static func toneStarts(_ url: URL) async throws -> [Double] {
		let data = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-nostdin","-i",url.path,"-map","0:a:0","-af","aresample=48000:first_pts=0",
			"-ac","1","-f","f32le","-"
		]).standardOutput
		var events = [Double]()
		data.withUnsafeBytes { bytes in
			for pos in stride(from: 0, to: bytes.count, by: 4) {
				let time = Double(pos / 4) / 48000
				if time - (events.last ?? -1) > 0.3, abs(bytes.loadUnaligned(fromByteOffset: pos, as: Float.self)) > 0.04 {
					events.append(time)
				}
			}
		}
		return events
	}

	static func flashes(_ url: URL) async throws -> [Double] {
		let asset = AVURLAsset(url: url)
		let reader = try AVAssetReader(asset: asset)
		let track = try await asset.loadTracks(withMediaType: .video)[0]
		let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
		reader.add(frames)
		guard reader.startReading() else { throw Failure.mismatch("start") }
		var events = [Double]()
		while let frame = frames.copyNextSampleBuffer(), let pixels = CMSampleBufferGetImageBuffer(frame) {
			CVPixelBufferLockBaseAddress(pixels, .readOnly)
			defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
			let time = CMSampleBufferGetPresentationTimeStamp(frame).seconds
			if time - (events.last ?? -1) > 0.3, let base = CVPixelBufferGetBaseAddress(pixels),
				base.load(as: UInt8.self) > 160 { events.append(time) }
		}
		guard reader.status == .completed else { throw Failure.mismatch("frame read") }
		return events
	}

	static func compare(_ label: String, _ actual: [Double], _ expected: [Double], tolerance: Double = 0.002) throws {
		guard actual.count == expected.count, zip(actual, expected).allSatisfy({ abs($0 - $1) <= tolerance }) else {
			throw Failure.mismatch("\(label) actual \(actual) expected \(expected)")
		}
		print("PASS: \(label) \(actual)")
	}

	@MainActor static func check(root: URL, rate: Int) async throws {
		let source = root.appendingPathComponent("source-\(rate).mov")
		let software = CommandLine.arguments.contains("--software")
		let cadence = rate == 44100 ? "30000/1001" : "30"
		let variation = rate == 96000 ? ",select='not(eq(mod(n,5),1))'" : ""
		let channels = rate == 44100 || rate == 32000 ? 1 : 2
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-nostdin","-f","lavfi","-i",
			"color=black:s=160x96:r=\(cadence):d=3,drawbox=c=white:t=fill:enable='between(n,12,14)+between(n,45,47)+between(n,78,80)'\(variation)",
			"-itsoffset","0.08","-f","lavfi","-i",
			"aevalsrc='0.6*sin(2*PI*440*t)*(between(t,0.32,0.42)+between(t,1.42,1.52)+between(t,2.52,2.62))':s=\(rate):d=2.92",
			"-fps_mode","passthrough","-c:v",software ? "mpeg4" : "h264_videotoolbox","-c:a","pcm_s16le","-ac",String(channels),source.path
		])
		let video = try await flashes(source)
		try compare("source \(rate)", try await toneStarts(source), video, tolerance: 0.004)
		let segments = [0,2,1].map { SourceSegment(sourceRange: .init(start: ProjectTime(seconds: Double($0)), duration: ProjectTime(seconds: 1))) }
		let expected = [0.4, 1.6, 2.5]
		let adjusted = try await FFmpegTimelineEffectRenderer.renderAudio(sourceURL: source, segments: segments,
			settings: .neutral, stereo: true, sourceChannels: channels, sampleRate: rate)
		defer { try? FileManager.default.removeItem(at: adjusted) }
		try compare("adjusted audio", try await toneStarts(adjusted), expected)
		if !software {
			let clip = root.appendingPathComponent("clip-\(rate).mp4")
			try await FFmpegClipExporter.export(sourceURL: source, sourceRanges: segments.map { $0.sourceRange.cmTimeRange },
				hasAudio: true, format: .h264MP4, to: clip, audioMode: .highQualityStereo, progress: { _ in })
			try compare("clip picture", try await flashes(clip), expected, tolerance: 0.004)
			try compare("clip audio", try await toneStarts(clip), expected)
			let converted = root.appendingPathComponent("speech-\(rate).mp4")
			try await FFmpegClipExporter.export(sourceURL: source, sourceRanges: segments.map { $0.sourceRange.cmTimeRange },
				hasAudio: true, format: .h264MP4, to: converted, audioMode: .highQualityStereo,
				settings: .init(quality: .custom, channels: .mono, sampleRate: 22050, kbps: 64), progress: { _ in })
			try compare("converted clip", try await toneStarts(converted), expected)
		}

		var isolation = ClipFilter(kind: .vocalIsolation)
		isolation.values["mix"] = 50
		let filters = [isolation, ClipFilter(kind: .evenVolume), ClipFilter(kind: .limitPeaks)]
		let filtered = try await ClipFilterRenderer.render(source: source, filters: filters,
			audio: true, duration: 3, segments: segments)
		defer { try? FileManager.default.removeItem(at: filtered) }
		try compare("combined effects", try await toneStarts(filtered), expected)
		if rate == 48000 {
			let multiple = root.appendingPathComponent("alternate.mov")
			_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
				"-v","error","-nostdin","-i",source.path,"-f","lavfi","-i","anullsrc=r=48000:cl=5.1",
				"-t","3","-map","0:v","-map","1:a","-map","0:a","-c:v","copy","-c:a","pcm_s16le",multiple.path])
			let probe = try await FFmpegMediaProbe.inspect(url: multiple)
			guard probe.editingAudioIndex == 1 else { throw Failure.mismatch("alternate audio") }
			let alternate = try await ClipFilterRenderer.render(source: multiple, filters: filters,
				audio: true, duration: 3, segments: segments)
			defer { try? FileManager.default.removeItem(at: alternate) }
			try compare("alternate stereo", try await toneStarts(alternate), expected)
		}
		let voice = try await VoiceAudioProcessor.render(source: source, settings: VoiceAdjustment(evenOut: true),
			segments: segments, trimOutput: true)
		defer { try? FileManager.default.removeItem(at: voice) }
		try compare("voice smoothing", try await toneStarts(voice), expected)
		let fps = rate == 44100 ? 30000.0 / 1001 : 30
		let asset = MediaAssetRecord(name: "Timing", originalPath: source.path, duration: ProjectTime(seconds: 3),
			naturalWidth: 160, naturalHeight: 96, frameRate: fps, hasAudio: true,
			sourceEdit: segments, playbackMode: .nativePassthrough)
		var project = TrimatoProject(name: "Synchronization")
		project.format = ProjectFormat(mode: .custom, width: 160, height: 96, frameRate: fps)
		project.media = [asset]
		func cut() -> TimelineClip {
			TimelineClip(assetID: asset.id, name: "Timing", segments: segments, timelineStart: .zero)
		}
		var sound = cut()
		sound.filters = filters
		project.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: [cut()]),
			TimelineTrack(name: "Sound", kind: .audio, role: .primaryAudio, clips: [sound])]
		let urls = [asset.id: source]
		try await checkProject(project, urls: urls, expected: expected, fps: fps, root: root, label: String(rate))
	}

	@MainActor static func checkProject(_ project: TrimatoProject, urls: [UUID: URL], expected: [Double],
		fps: Double, root: URL, label: String) async throws {
		let result = try await ProjectCompositionBuilder.build(project: project, mediaURLs: urls, purpose: .preview,
			preserveHDR: false, audioMode: .highQualityStereo)
		defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
		let preview = root.appendingPathComponent("preview-\(label).wav")
		try await AudioOnlyExporter.export(asset: result.playbackAsset, audioMix: result.audioMix,
			timeRange: CMTimeRange(start: .zero, duration: project.duration.cmTime), format: .wav24, to: preview, progress: { _ in })
		try compare("preview audio", try await toneStarts(preview), expected)
		if label == "96000" || label == "mixed" {
			let original = try await FFmpegMediaProbe.inspect(url: preview)
			guard original.audioStream?.sampleRate == "96000" else { throw Failure.mismatch("lossless rate") }
			let aac = root.appendingPathComponent("\(label).m4a")
			try await AudioOnlyExporter.export(asset: result.playbackAsset, audioMix: result.audioMix,
				timeRange: CMTimeRange(start: .zero, duration: project.duration.cmTime), format: .m4a, to: aac, progress: { _ in })
			try compare("M4A", try await toneStarts(aac), expected)
		}
		let choice = AudioExportSettings(quality: .custom, channels: .mono, sampleRate: 32000, kbps: 64)
		let spoken = root.appendingPathComponent("spoken-\(label).m4a")
		try await ProjectExporter.export(project: project, mediaURLs: urls, format: .m4a, to: spoken,
			audioMode: .highQualityStereo, settings: choice, progress: { _ in }, preserveHDR: false)
		try compare("spoken project", try await toneStarts(spoken), expected)
		if CommandLine.arguments.contains("--software") { return }
		if label == "mixed" {
			for format in [ExportFormat.h264QuickTime, .compactMP4, .h264MP4] {
				let url = root.appendingPathComponent("converted-\(format).\(format.fileExtension)")
				try await ProjectExporter.export(project: project, mediaURLs: urls, format: format, to: url,
					audioMode: .highQualityStereo, settings: choice, progress: { _ in }, preserveHDR: false,
					webOptimized: format == .h264MP4)
				try compare("converted movie", try await toneStarts(url), expected)
				try compare("converted picture", try await flashes(url), expected, tolerance: 1 / fps + 0.003)
			}
		}
		for format in [ExportFormat.h264MP4, .compactMP4] {
			let movie = root.appendingPathComponent("\(label)-\(format).mp4")
			try await ProjectExporter.export(project: project, mediaURLs: urls, format: format, to: movie,
				audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			try compare("\(format) audio", try await toneStarts(movie), expected)
			try compare("\(format) picture", try await flashes(movie), expected, tolerance: 1 / fps + 0.003)
		}
	}
}
