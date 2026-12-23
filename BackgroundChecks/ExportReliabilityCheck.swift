import AppKit
import AVFoundation
@testable import Trimato

/// File-only integration checks. Pass the repository's test_videos directory.
@main struct ExportReliabilityCheck {
	enum Failure: Error { case injected, unexpected }
	@MainActor static func main() async {
		setbuf(stdout, nil)
		do {
			precondition(NSApp == nil)
			try await check()
			precondition(NSApp == nil)
		} catch {
			print("FAIL: \(error)")
			exit(1)
		}
	}

	@MainActor static func check() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		if CommandLine.arguments.contains(where: { ["--4k", "--retry-4k", "--duration-4k"].contains($0) }) {
			try await compareNetworkOptimization(root: root)
			return
		}
		try timingChecks()
		if CommandLine.arguments.contains("--timing") { return }
		try await nativeActivity(root: root)
		let wait = WriterReadiness(limit: .seconds(3))
		let now = SuspendingClock.now
		try wait.check(now: now)
		wait.advanced()
		try wait.check(now: now + .seconds(4))
		do {
			try wait.check(now: now + .seconds(8))
			throw Failure.unexpected
		} catch ExportFailure.stalled {}
		let fail: @Sendable () async throws -> Void = { throw Failure.injected }
		let blocked: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
		for videoFails in [true, false] {
			let start = ContinuousClock.now
			do {
				try await AssetSamplePump.deliver(videoFails ? fail : blocked, audio: videoFails ? blocked : fail, readiness: WriterReadiness())
				throw Failure.unexpected
			} catch Failure.injected {}
			guard ContinuousClock.now - start < .seconds(3) else { throw Failure.unexpected }
		}
		do {
			try await AssetSamplePump.deliver(blocked, audio: blocked, readiness: WriterReadiness(limit: .milliseconds(50)))
			throw Failure.unexpected
		} catch ExportFailure.stalled {}
		print("PASS: independent watchdog interrupted stalled media tasks")
		print("PASS: first failure cancels either peer, readiness deadline resets with activity")
		let pipe = root.appendingPathComponent("stalled.mov")
		guard mkfifo(pipe.path, 0o600) == 0 else { throw Failure.unexpected }
		let handle = open(pipe.path, O_RDWR | O_NONBLOCK)
		guard handle >= 0 else { throw Failure.unexpected }
		defer { close(handle) }
		let start = ContinuousClock.now
		do {
			_ = try await ExportOutputValidator.inspect(pipe, limit: .milliseconds(500))
			throw Failure.unexpected
		} catch ExportFailure.verificationTimeout {
			guard ExportFailure.verificationTimeout.localizedDescription.contains("too long") else { throw Failure.unexpected }
		}
		guard ContinuousClock.now - start < .seconds(6) else { throw Failure.unexpected }
		print("PASS: deadline cancelled an actual blocked media inspection")
		let source = root.appendingPathComponent("fixture.mp4")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-nostdin","-f","lavfi","-i","color=c=blue:s=320x180:r=24:d=12","-f","lavfi","-i","sine=frequency=220:sample_rate=48000:duration=12","-c:v","h264_videotoolbox","-allow_sw","1","-c:a","aac","-ac","2",source.path])
		try await interruptedAudio(source: source, root: root, gap: false)
		try await interruptedAudio(source: source, root: root, gap: true)
		try await resumeVideo(source: source, root: root, skipFrame: false)
		try await resumeVideo(source: source, root: root, skipFrame: true)
		if CommandLine.arguments.contains("--resume") { return }
		for timeout in [false, true] {
			try await blockedRead(source: source, root: root, timeout: timeout)
		}
		func segment(_ seconds: Double) -> SourceSegment {
			SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: seconds)))
		}
		let asset = MediaAssetRecord(name: "Fixture", originalPath: source.path, duration: ProjectTime(seconds: 12), naturalWidth: 320, naturalHeight: 180, frameRate: 24, hasAudio: true, sourceEdit: [segment(12)], playbackMode: .nativePassthrough)
		func clip(_ start: Double, _ length: Double) -> TimelineClip {
			TimelineClip(assetID: asset.id, name: "Fixture", segments: [segment(length)], timelineStart: ProjectTime(seconds: start))
		}
		func project(_ count: Int, audioTail: Bool) -> TrimatoProject {
			var project = TrimatoProject(name: "Reliability")
			project.format = ProjectFormat(mode: .custom, width: 320, height: 180, frameRate: 24)
			project.media = [asset]
			var picture = [TimelineClip](), audio = [TimelineClip](), extra = [TimelineClip]()
			for index in 0..<count {
				let time = Double(index * 12)
				picture.append(clip(time, index == count - 1 && audioTail ? 10 : 12))
				audio.append(clip(time, audioTail ? 12 : 9))
				extra.append(clip(time + 2, 3))
			}
			project.tracks = [
				TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: picture),
				TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: audio),
				TimelineTrack(name: "Mix", kind: .audio, clips: extra),
				TimelineTrack(name: "Layer", kind: .video, clips: [clip(3, 2)])
			]
			return project
		}
		let urls = [asset.id: source]
		let retryURL = root.appendingPathComponent("recovery.mp4")
		let retryLog = root.appendingPathComponent("recovery.txt")
		let recoveryRange = ProjectTimeRange(start: ProjectTime(seconds: 8.25), duration: ProjectTime(seconds: 5.5))
		let movie = project(2, audioTail: false)
		let retryReport = ExportReport(project: movie, format: .h264MP4, audio: .highQualityStereo,
			range: recoveryRange, destination: retryURL, captions: .none, descriptions: false, chapters: false, file: retryLog)
		var retries = 0
		try await ExportReport.$current.withValue(retryReport) {
			try await ProjectExporter.export(project: movie, mediaURLs: urls, timeRange: recoveryRange,
				format: .h264MP4, to: retryURL, audioMode: .highQualityStereo,
				onRetry: { retries += 1 }, progress: { retryReport.progress($0) }, preserveHDR: false, nativeStallLimit: .zero)
		}
		retryReport.finish(.completed)
		let log = String(decoding: await ExportReport.snapshot(file: retryLog) ?? Data(), as: UTF8.self)
		let info = try await ExportOutputValidator.inspect(retryURL)
		guard retries == 1, log.components(separatedBy: "Retrying broad compatibility MP4").count == 2,
			log.contains("Broad compatibility MP4 retry completed"), !log.contains(root.path),
			info.videoStream?.codecName == "h264", info.videoStream?.width == 320, info.videoStream?.height == 180,
			info.frameRate == 24, info.audioStream?.codecName == "aac", abs(info.duration - 5.5) < 0.06 else {
			throw Failure.unexpected
		}
		let decoded = try await samples(AVURLAsset(url: retryURL), index: 0)
		guard decoded.channels == 2, decoded.values.prefix(24000).contains(where: { abs($0) > 0.001 }),
			decoded.values.dropFirst(96000).prefix(48000).allSatisfy({ abs($0) < 0.001 }),
			decoded.values.suffix(24000).contains(where: { abs($0) > 0.001 }) else { throw Failure.unexpected }
		print("PASS: forced native timeout retried once, retained selected range, H.264 and stereo AAC across gap")
		let sentinel = Data("Previous movie".utf8)
		let nonMP4 = root.appendingPathComponent("previous.mov")
		try sentinel.write(to: nonMP4)
		do {
			try await ProjectExporter.export(project: movie, mediaURLs: urls,
				format: .h264QuickTime, to: nonMP4, audioMode: .highQualityStereo,
				progress: { _ in }, preserveHDR: false, nativeStallLimit: .zero)
			throw Failure.unexpected
		} catch ExportFailure.stalled {}
		guard try Data(contentsOf: nonMP4) == sentinel else { throw Failure.unexpected }
		print("PASS: a stalled QuickTime export preserved the destination without changing format")
		if CommandLine.arguments.contains("--retry") { return }
		// A nonzero start must be applied to both readers. The last part of the
		// range crosses an audio gap and then resumes on the next clip.
		let range = ProjectTimeRange(start: ProjectTime(seconds: 8.25), duration: ProjectTime(seconds: 5.5))
		let spoken = root.appendingPathComponent("spoken.m4a")
		try await ProjectExporter.export(project: project(2, audioTail: false), mediaURLs: urls, timeRange: range,
			format: .m4a, to: spoken, audioMode: .highQualityStereo,
			settings: .preset(.standardSpeech, sourceRate: 48000), progress: { _ in })
		let selected = try await ExportOutputValidator.inspect(spoken)
		guard abs(selected.duration - 5.5) < 0.01, selected.audioStream?.channels == 1 else { throw Failure.unexpected }
		for includeAudio in [true, false] {
			var movie = project(2, audioTail: false)
			if !includeAudio { movie.tracks.removeAll { $0.kind == .audio } }
			let url = root.appendingPathComponent("range-\(includeAudio).mp4")
			try await ProjectExporter.export(project: movie, mediaURLs: urls, timeRange: range, format: .compactMP4,
				to: url, audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			let info = try await ExportOutputValidator.inspect(url)
			guard abs(info.duration - 5.5) < 0.06, info.frameRate == 24, info.videoStream?.codecName == "h264",
				info.videoStream?.width == 320, info.videoStream?.height == 180,
				info.hasAudio == includeAudio else { throw Failure.unexpected }
			if includeAudio {
				guard info.audioStream?.codecName == "aac" else { throw Failure.unexpected }
				let audio = try await samples(AVURLAsset(url: url), index: 0)
				func audible(_ second: Double) -> Bool {
					let offset = Int(second * 48000) * audio.channels
					return audio.values.dropFirst(offset).prefix(4096).contains { abs($0) > 0.001 }
				}
				guard audible(0.25), !audible(2), audible(4.5) else { throw Failure.unexpected }
			}
		}
		print("PASS: compact H.264 range with and without AAC, decoded timing across a gap")
		if CommandLine.arguments.contains("--ranges") { return }
		let long = project(70, audioTail: true)
		let existing = root.appendingPathComponent("existing.mp4")
		let original = Data("Previous export".utf8)
		try original.write(to: existing)
		for format: ExportFormat in [.compactMP4, .compactMP4, .compactMP4, .h264MP4] {
			let task = Task {
				try await ProjectExporter.export(project: long, mediaURLs: urls, format: format, to: existing,
					audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			}
			try await Task.sleep(for: .milliseconds(650))
			task.cancel()
			do { try await task.value; throw Failure.unexpected } catch is CancellationError {}
			guard try Data(contentsOf: existing) == original else { throw Failure.unexpected }
			print("PASS: cancelled \(format) preserved destination")
		}
		for format: ExportFormat in [.wav, .m4a, .compactMP4, .h264MP4, .hevcMP4, .proRes422LT] {
			for tail in [false, true] {
				let movie = project(2, audioTail: tail)
				let url = root.appendingPathComponent("\(format)-\(tail).\(format.fileExtension)")
				print("Export \(format) audio tail=\(tail)")
				let file = root.appendingPathComponent("report.txt")
				let report = ExportReport(project: movie, format: format, audio: .highQualityStereo, range: nil,
					destination: url, captions: .none, descriptions: false, chapters: false, file: file)
				do {
					try await ExportReport.$current.withValue(report) {
						try await ProjectExporter.export(project: movie, mediaURLs: urls, format: format, to: url, audioMode: .highQualityStereo, progress: { report.progress($0) }, preserveHDR: false)
					}
					report.finish(.completed)
				} catch {
					report.finish(.failed)
					print(String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self))
					throw error
				}
				try await ExportOutputValidator.validate(url, duration: 24, video: !format.isAudioOnly, audio: true)
				if format == .wav && !tail {
					let wave = try AVAudioFile(forReading: url)
					func peak(at second: Int) throws -> Float {
						wave.framePosition = AVAudioFramePosition(second * Int(wave.processingFormat.sampleRate))
						let buffer = AVAudioPCMBuffer(pcmFormat: wave.processingFormat, frameCapacity: 4096)!
						try wave.read(into: buffer)
						guard buffer.frameLength == 4096 else { throw Failure.unexpected }
						return UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 4096).map(abs).max()!
					}
					guard try peak(at: 10) < 0.0002, try peak(at: 15) > 0.001, try peak(at: 23) < 0.0002 else { throw Failure.unexpected }
					print("PASS: decoded internal gap, audible middle and silent tail")
				}
			}
		}
		print("PASS: unequal audio and video, gaps, mixed tracks, six formats")
		let marked = project(2, audioTail: false)
		for rangeStart in [18.0, 22.0] {
			let range = ProjectTimeRange(start: ProjectTime(seconds: rangeStart), duration: ProjectTime(seconds: 24 - rangeStart))
			let url = root.appendingPathComponent("marked.wav")
			try await ProjectExporter.export(project: marked, mediaURLs: urls, timeRange: range,
				format: .wav, to: url, audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			try await ExportOutputValidator.validate(url, duration: range.duration.seconds, video: false, audio: true)
		}
		print("PASS: marked audio ranges ending in silence and entirely silent")
		do {
			try await ProjectExporter.export(project: marked, mediaURLs: urls, timeRange: ProjectTimeRange(start: .zero, duration: .zero),
				format: .compactMP4, to: existing, audioMode: .highQualityStereo, progress: { _ in }, preserveHDR: false)
			throw Failure.unexpected
		} catch ProjectExporter.ExportRangeError.invalidRange {}
		guard try Data(contentsOf: existing) == original else { throw Failure.unexpected }
		print("PASS: failed export preserved destination")
		let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
		for name in ["4K_30fps.MOV", "4K_60fps.mov"] {
			let url = fixtures.appendingPathComponent(name)
			let out = try await SpatialAudioRenderPlan(source: url, duration: 1, regions: [.init(sourceStart: 0, start: 0, duration: 1, gain: 0.5)]).render()
			defer { try? FileManager.default.removeItem(at: out) }
			for index in 0..<2 {
				let before = try await samples(AVURLAsset(url: url), index: index)
				let after = try await samples(AVURLAsset(url: out), index: index)
				guard before.channels == after.channels, after.values.count == 48000 * before.channels,
					before.values.count >= after.values.count, zip(before.values, after.values).allSatisfy({ abs($0 * 0.5 - $1) < 0.000001 }) else { throw Failure.unexpected }
			}
			print("PASS: spatial and stereo sample comparison \(name)")
		}
		let format: ExportFormat = CommandLine.arguments.contains("--broad") ? .h264MP4 : .compactMP4
		for attempt in 1...(CommandLine.arguments.contains("--stress") ? 10 : 3) {
			print("Rendering 14-minute project, \(format.rawValue) pass \(attempt)")
			let file = root.appendingPathComponent("long.txt")
			let report = ExportReport(project: long, format: format, audio: .highQualityStereo, range: nil,
				destination: existing, captions: .none, descriptions: false, chapters: false, file: file)
			try await ExportReport.$current.withValue(report) {
				try await ProjectExporter.export(project: long, mediaURLs: urls, format: format, to: existing, audioMode: .highQualityStereo, progress: { report.progress($0) }, preserveHDR: false)
			}
			report.finish(.completed)
			let summary = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
			guard summary.contains("Result: Completed") else { throw Failure.unexpected }
			if summary.contains("Restarting video read") { print("Recovered blocked video read") }
			if format == .compactMP4 {
				guard summary.contains("audio=finished"), summary.contains("video=finished") else { throw Failure.unexpected }
			} else {
				guard summary.contains("Native network optimization=false"), summary.contains("Source audio rate="),
					summary.contains("Output video start="), summary.contains("Encoding with AVAssetExportSession"), summary.contains("state=exporting"),
					summary.contains("staged bytes="), summary.contains("scratch bytes="),
					!summary.contains(root.path), !summary.contains("Retrying") else { throw Failure.unexpected }
			}
			try await ExportOutputValidator.validate(existing, duration: 840, video: true, audio: true)
			print("PASS: 14-minute four-track export")
		}
	}
	static func timingChecks() throws {
		// Reconstruct the observed timestamps with a known 8192-frame PCM block.
		let end = ProjectTime(seconds: 806.09007).cmTime
		let start = CMTime(value: 38692014, timescale: 48000)
		guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
			channels: 2, interleaved: true) else { throw Failure.unexpected }
		var block: CMBlockBuffer?
		var frameBytes = 8
		let length = frameBytes * 8192
		var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
			presentationTimeStamp: start, decodeTimeStamp: .invalid)
		var buffer: CMSampleBuffer?
		guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
			blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0,
			blockBufferOut: &block) == noErr, let block,
			CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: pcm.formatDescription,
				sampleCount: 8192, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
				sampleSizeArray: &frameBytes, sampleBufferOut: &buffer) == noErr, let buffer,
			abs((start + CMSampleBufferGetDuration(buffer)).seconds - 806.254292) < 0.000001,
			let clipped = try AssetSamplePump.boundedAudio(buffer, end: end),
			CMSampleBufferGetNumSamples(clipped) == 310,
			CMSampleBufferGetPresentationTimeStamp(clipped) == start,
			abs((start + CMSampleBufferGetDuration(clipped) - end).seconds) < 1.0 / 48000,
			try AssetSamplePump.boundedAudio(buffer, end: start) == nil else { throw Failure.unexpected }
		print("PASS: reproduced 806.254292 seconds and bounded the last audio block to within one sample of 806.09007")
		typealias Probe = FFmpegMediaProbe.Report
		func verify(_ video: Double, _ audio: Double, _ container: Double, soundEnd: Double = 806.09007) throws {
			let probe = Probe(streams: [
				.init(codecType: "video", duration: String(video), averageFrameRate: "30000/1001"),
				.init(codecType: "audio", duration: String(audio))
			], format: .init(duration: String(container)))
			try ExportOutputValidator.verify(probe, duration: end.seconds, video: true, audio: true,
				ends: .init(video: end.seconds, audio: soundEnd))
		}
		let silent = Probe(streams: [.init(codecType: "video", duration: "0.5")], format: .init(duration: "0.5"))
		do {
			try ExportOutputValidator.verify(silent, duration: 0.5, video: true, audio: true, ends: nil)
			throw Failure.unexpected
		} catch ExportFailure.incomplete {}
		do {
			try ExportOutputValidator.verify(silent, duration: 0.5, video: true, audio: true, ends: .init(video: 0.5, audio: 0.5))
			throw Failure.unexpected
		} catch ExportFailure.missingSound {}
		try verify(806.1053, 806.09007, 806.254292)
		try verify(806.1053, 802, 806.1053, soundEnd: 802)
		do { try verify(806.1053, 806.254292, 806.254292); throw Failure.unexpected } catch ExportFailure.tooLong {}
		do { try verify(806.1053, 806.09007, 807); throw Failure.unexpected } catch ExportFailure.tooLong {}
		do { try verify(805, 806.09007, 806.09007); throw Failure.unexpected } catch ExportFailure.shortPicture {}
		do { try verify(806.09007, 805, 806.09007); throw Failure.unexpected } catch ExportFailure.shortSound {}
		do { try verify(805, 805, 805); throw Failure.unexpected } catch ExportFailure.incomplete {}
		print("PASS: container padding and intentional audio tail accepted, missing endings and extra media rejected")
	}

	static func nativeActivity(root: URL) async throws {
		var activity = NativeExportActivity(limit: .seconds(300))
		let now = SuspendingClock.now
		func stalled(_ seconds: Int, _ output: Int64, _ scratch: Int64,
					 _ status: AVAssetExportSession.Status = .exporting, _ progress: Float = 0.90002) -> Bool {
			activity.stalled(progress: progress, status: status, bytes: .init(output: output, scratch: scratch),
				now: now + .seconds(seconds))
		}
		guard !stalled(0, 0, 0), !stalled(295, 0, 100), !stalled(590, 80, 100),
			!stalled(880, 80, 100, .exporting, 0.91),
			!stalled(1179, 80, 100, .exporting, 0.91), stalled(1180, 80, 100, .exporting, 0.91),
			!stalled(1600, 80, 100, .completed, 1) else { throw Failure.unexpected }
		let scratch = root.appendingPathComponent("scratch", isDirectory: true)
		try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
		let out = root.appendingPathComponent("output")
		try Data(count: 78).write(to: out)
		try Data(count: 125).write(to: scratch.appendingPathComponent("private"))
		let files = ExportFileObservation()
		let timer = files.start(out, scratch: scratch)
		defer { timer.cancel() }
		for _ in 0..<50 where files.bytes == nil { try await Task.sleep(for: .milliseconds(40)) }
		guard files.bytes == .init(output: 78, scratch: 125) else { throw Failure.unexpected }
		print("PASS: file activity extends five-minute deadline, no progress expires it, completed exports stay complete")
	}

	@MainActor static func compareNetworkOptimization(root: URL) async throws {
		let source = root.appendingPathComponent("generated.mp4")
		let retry = CommandLine.arguments.contains("--retry-4k")
		let seconds = retry ? 6.0 : 162.0
		let length = seconds - 0.9774825
		print("Generating 4K stereo test media")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
			"-v","error","-nostdin","-f","lavfi","-i","testsrc2=s=320x180:r=30000/1001:d=\(seconds)",
			"-f","lavfi","-i","sine=frequency=440:sample_rate=48000:duration=\(seconds)",
			"-vf","scale=3840:2160:flags=neighbor","-c:v","h264_videotoolbox","-b:v","12M",
			"-c:a","aac","-ac","2",source.path])
		func segment(_ length: Double) -> SourceSegment {
			SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: length)))
		}
		let fps = 30000.0 / 1001
		let asset = MediaAssetRecord(name: "Test", originalPath: source.path, duration: ProjectTime(seconds: seconds),
			naturalWidth: 3840, naturalHeight: 2160, frameRate: fps, hasAudio: true,
			sourceEdit: [segment(seconds)], playbackMode: .nativePassthrough)
		var project = TrimatoProject(name: "4K comparison")
		project.format = ProjectFormat(mode: .custom, width: 3840, height: 2160, frameRate: fps)
		project.media = [asset]
		func clips() -> [TimelineClip] {
			(0..<5).map { index in
				TimelineClip(assetID: asset.id, name: "Test", segments: [segment(index == 4 ? seconds : length)],
					timelineStart: ProjectTime(seconds: Double(index) * length))
			}
		}
		project.tracks = [TimelineTrack(name: "Picture", kind: .video, role: .primaryVideo, clips: clips()),
			TimelineTrack(name: "Audio", kind: .audio, role: .primaryAudio, clips: clips())]
		if CommandLine.arguments.contains("--isolation") {
			try project.setTrackEffects(trackID: project.tracks[1].id, filters: [ClipFilter(kind: .vocalIsolation)], applying: [.vocalIsolation])
		}
		if CommandLine.arguments.contains("--duration-4k") {
			guard abs(project.duration.seconds - 806.09007) < 0.000001 else { throw Failure.unexpected }
			for format in [ExportFormat.compactMP4, .h264MP4] {
				print("Rendering \(format) with five clips at \(project.duration.seconds) seconds")
				let url = root.appendingPathComponent("duration-\(format).mp4")
				defer { try? FileManager.default.removeItem(at: url) }
				let file = root.appendingPathComponent("duration-4k.txt")
				let report = ExportReport(project: project, format: format, audio: .highQualityStereo, range: nil,
					destination: url, captions: .none, descriptions: false, chapters: false, file: file)
				do {
					try await ExportReport.$current.withValue(report) {
						try await ProjectExporter.export(project: project, mediaURLs: [asset.id: source],
							format: format, to: url, audioMode: .highQualityStereo,
							progress: { report.progress($0) }, preserveHDR: true)
					}
					report.finish(.completed)
				} catch {
					report.finish(.failed)
					print(String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self).prefix(1600))
					throw error
				}
				let output = try await ExportOutputValidator.inspect(url)
				let log = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
				print(log.split(separator: "\n").filter { $0.contains("Checking duration") || $0.contains("Final audio") || $0.contains("Retrying") })
				guard output.videoStream?.width == 3840, output.videoStream?.height == 2160,
					output.videoStream?.codecName == "h264", abs((output.frameRate ?? 0) - fps) < 0.05,
					output.audioStream?.channels == 2, output.audioStream?.codecName == "aac",
					abs((output.videoStream?.endSeconds ?? 0) - project.duration.seconds) < 0.08,
					abs((output.audioStream?.endSeconds ?? 0) - project.duration.seconds) < 0.08,
					abs(output.duration - project.duration.seconds) < 0.08 else { throw Failure.unexpected }
				print("PASS: \(format) 4K movie, video and audio endings")
			}
			return
		}
		if retry {
			let url = root.appendingPathComponent("4k-recovery.mp4")
			let file = root.appendingPathComponent("4k.txt")
			let report = ExportReport(project: project, format: .h264MP4, audio: .highQualityStereo, range: nil,
				destination: url, captions: .none, descriptions: false, chapters: false, file: file)
			try await ExportReport.$current.withValue(report) {
				try await ProjectExporter.export(project: project, mediaURLs: [asset.id: source],
					format: .h264MP4, to: url, audioMode: .highQualityStereo,
					progress: { report.progress($0) }, preserveHDR: true, nativeStallLimit: .zero)
			}
			report.finish(.completed)
			let log = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
			let output = try await ExportOutputValidator.inspect(url)
			guard log.contains("Broad compatibility MP4 retry completed"),
				output.videoStream?.width == 3840, output.videoStream?.height == 2160,
				output.videoStream?.codecName == "h264", abs((output.frameRate ?? 0) - fps) < 0.05,
				output.audioStream?.channels == 2, output.audioStream?.codecName == "aac",
				abs(output.duration - project.duration.seconds) < 0.08 else {
				print("Unexpected output: \(output)")
				throw Failure.unexpected
			}
			print("PASS: 4K replay after timeout, five edits, 29.97 fps H.264 and stereo AAC")
			return
		}
		let result = try await ProjectCompositionBuilder.build(project: project, mediaURLs: [asset.id: source],
			purpose: .finalExport, preserveHDR: true, audioMode: .highQualityStereo)
		defer { for url in result.temporaryMediaURLs { ProxyMediaManager.removeProxy(at: url) } }
		for optimize in [true, false] {
			let url = root.appendingPathComponent("network-\(optimize).mp4")
			defer { try? FileManager.default.removeItem(at: url) }
			guard let session = AVAssetExportSession(asset: result.composition, presetName: AVAssetExportPresetHighestQuality) else { throw Failure.unexpected }
			session.videoComposition = result.videoComposition
			session.audioMix = result.audioMix
			session.timeRange = CMTimeRange(start: .zero, duration: project.duration.cmTime)
			session.shouldOptimizeForNetworkUse = optimize
			let start = ContinuousClock.now
			print("4K network optimization=\(optimize), duration=\(project.duration.seconds)")
			try await ProjectExporter.monitoredExport(session, to: url, as: .mp4, limit: .seconds(300))
			try await ExportOutputValidator.validate(url, duration: project.duration.seconds, video: true, audio: true)
			print("PASS: 4K optimization=\(optimize) in \(start.duration(to: .now))")
		}
	}

	// Deliberately withhold frame 38 until the replacement reader has finished.
	private final class DelayedFrame: @unchecked Sendable {
		let output: AVAssetReaderOutput
		let release = DispatchSemaphore(value: 0)
		init(_ output: AVAssetReaderOutput) { self.output = output }
		func read() -> CMSampleBuffer? {
			let sample = output.copyNextSampleBuffer()
			if let sample, CMSampleBufferGetPresentationTimeStamp(sample) == CMTime(value: 37, timescale: 24) {
				_ = release.wait(timeout: .now() + 8)
			}
			return sample
		}
	}

	static func resumeVideo(source: URL, root: URL, skipFrame: Bool) async throws {
		let asset = AVURLAsset(url: source)
		let tracks = try await asset.loadTracks(withMediaType: .video)
		let composition = try await VideoColorPolicy.composition(for: asset, policy: .sdr)
		let factory: AssetSamplePump.Restart = { start in
			let reader = try AVAssetReader(asset: asset)
			let position = skipFrame && start > .zero ? start + composition.frameDuration : start
			reader.timeRange = CMTimeRange(start: position, end: CMTime(value: 4, timescale: 1))
			let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks,
				videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
			output.videoComposition = composition
			output.alwaysCopiesSampleData = false
			reader.add(output)
			return (reader, output)
		}
		let (reader, output) = try factory(.zero)
		let delay = DelayedFrame(output)
		defer { delay.release.signal() }
		let url = root.appendingPathComponent(skipFrame ? "mismatch.mp4" : "handoff.mp4")
		let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
		let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
			AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
		writer.add(input)
		guard writer.startWriting(), reader.startReading() else { throw Failure.unexpected }
		writer.startSession(atSourceTime: .zero)
		let readiness = WriterReadiness(limit: .seconds(5))
		let pump = AssetSamplePump(reader: reader, writer: writer, input: input,
			samples: ExportSampleReader { delay.read() }, start: .zero, duration: 4,
			readerStop: ExportReaderStop(reader), readiness: readiness, readTimeout: 0.5, frameDuration: composition.frameDuration, restart: factory)
		do {
			try await AssetSamplePump.deliver({ try await pump.run() }, audio: nil, readiness: readiness)
			guard !skipFrame else { throw Failure.unexpected }
		} catch ExportFailure.stalled where skipFrame {
			writer.cancelWriting()
			print("PASS: rejected replacement video starting one frame late")
			return
		}
		try await WriterFinalization(writer).finish()
		guard writer.status == .completed, reader.status == .cancelled else { throw Failure.unexpected }
		let result = AVURLAsset(url: url)
		let check = try AVAssetReader(asset: result)
		let track = try await result.loadTracks(withMediaType: .video)[0]
		let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
		check.add(frames)
		guard check.startReading() else { throw Failure.unexpected }
		var count: Int64 = 0
		while let sample = frames.copyNextSampleBuffer() {
			guard CMSampleBufferGetPresentationTimeStamp(sample) == CMTime(value: count, timescale: 24) else { throw Failure.unexpected }
			count += 1
		}
		guard check.status == .completed, count == 96 else { throw Failure.unexpected }
		print("PASS: blocked video recovered at frame 38, all 96 decoded timestamps match")
	}

	// Hold a read past cancellation with a real writer callback, rather than
	// relying on a cooperative sleep that exits as soon as its task is cancelled.
	// Make a reader finish successfully after one second of a twelve-second
	// selection, or start one second late. Neither should reach finalization.
	static func interruptedAudio(source: URL, root: URL, gap: Bool) async throws {
		let asset = AVURLAsset(url: source)
		let tracks = try await asset.loadTracks(withMediaType: .audio)
		let range = CMTimeRange(start: .zero, duration: CMTime(value: 12, timescale: 1))
		let coverage = try await ExportOutputValidator.AudioCoverage(tracks: tracks, range: range, rate: 48000)
		let reader = try AVAssetReader(asset: asset)
		let one = CMTime(value: 1, timescale: 1)
		reader.timeRange = gap ? CMTimeRange(start: one, end: range.end) : CMTimeRange(start: .zero, duration: one)
		let format = AudioProcessingFormat(sampleRate: 48000, channels: 2)
		let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: format.floatPCMSettings)
		reader.add(output)
		let url = root.appendingPathComponent(UUID().uuidString + ".wav")
		let writer = try AVAssetWriter(outputURL: url, fileType: .wav)
		let input = AVAssetWriterInput(mediaType: .audio, outputSettings: format.pcmSettings(bitDepth: 16))
		writer.add(input)
		let stop = ExportReaderStop(reader)
		defer {
			stop.request()
			if writer.status == .writing { writer.cancelWriting() }
		}
		guard writer.startWriting(), reader.startReading() else { throw Failure.unexpected }
		writer.startSession(atSourceTime: .zero)
		let pump = AssetSamplePump(reader: reader, writer: writer, input: input,
			samples: ExportSampleReader(reader: reader, output: output), start: .zero, duration: 12,
			readerStop: stop, readiness: WriterReadiness(), audioCoverage: coverage)
		do {
			try await pump.run()
			throw Failure.unexpected
		} catch ExportFailure.shortSound {}
		print("PASS: rejected \(gap ? "missing first second" : "early audio completion") before writer finalization")
	}

	static func blockedRead(source: URL, root: URL, timeout: Bool) async throws {
		let asset = AVURLAsset(url: source)
		guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.unexpected }
		let reader = try AVAssetReader(asset: asset)
		let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
		reader.add(output)
		let stop = ExportReaderStop(reader)
		let url = root.appendingPathComponent(UUID().uuidString + ".wav")
		let writer = try AVAssetWriter(outputURL: url, fileType: .wav)
		let input = AVAssetWriterInput(mediaType: .audio, outputSettings: AudioProcessingFormat(sampleRate: 48000, channels: 2).pcmSettings(bitDepth: 16))
		writer.add(input)
		guard writer.startWriting(), reader.startReading() else { throw Failure.unexpected }
		writer.startSession(atSourceTime: .zero)
		let entered = DispatchSemaphore(value: 0)
		let release = DispatchSemaphore(value: 0)
		let returned = DispatchSemaphore(value: 0)
		defer { release.signal() }
		let blocked = ExportSampleReader {
			entered.signal()
			_ = release.wait(timeout: .now() + 12)
			returned.signal()
			return nil
		}
		let readiness = WriterReadiness(limit: timeout ? .milliseconds(50) : .seconds(300))
		let pump = AssetSamplePump(reader: reader, writer: writer, input: input, samples: blocked,
			start: .zero, duration: 12, readerStop: stop, readiness: readiness)
		let task = Task.detached {
			try await AssetSamplePump.deliver({ try await pump.run() }, audio: nil, readiness: readiness)
		}
		guard entered.wait(timeout: .now() + 4) == .success else { task.cancel(); throw Failure.unexpected }
		let start = ContinuousClock.now
		if !timeout { task.cancel() }
		do {
			try await task.value
			throw Failure.unexpected
		} catch is CancellationError where !timeout {
		} catch ExportFailure.stalled where timeout {}
		stop.request()
		writer.cancelWriting()
		guard ContinuousClock.now - start < .seconds(5), returned.wait(timeout: .now()) == .timedOut else { throw Failure.unexpected }
		release.signal()
		guard returned.wait(timeout: .now() + 2) == .success else { throw Failure.unexpected }
		print("PASS: \(timeout ? "deadline" : "cancellation") returned and writer closed before blocked sample was released")
	}

	static func samples(_ asset: AVAsset, index: Int) async throws -> (channels: Int, values: [Float]) {
		let track = try await asset.loadTracks(withMediaType: .audio)[index]
		let description = try await track.load(.formatDescriptions).first!
		let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)!.pointee
		let layout = try SpatialAudioPlan.channelLayout(description)
		let reader = try AVAssetReader(asset: asset)
		let output = AVAssetReaderTrackOutput(track: track, outputSettings: SpatialAudioRenderPlan.isNativeFloat(format) ? nil : [AVFormatIDKey: kAudioFormatLinearPCM,
			AVSampleRateKey: format.mSampleRate, AVNumberOfChannelsKey: format.mChannelsPerFrame,
			AVChannelLayoutKey: layout, AVLinearPCMBitDepthKey: 32,
			AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
		reader.add(output)
		precondition(reader.startReading())
		defer { reader.cancelReading() }
		var values: [Float] = []
		while let sample = output.copyNextSampleBuffer() {
			if CMSampleBufferGetNumSamples(sample) == 0 { continue }
			let block = CMSampleBufferGetDataBuffer(sample)!
			var data = Data(count: CMBlockBufferGetDataLength(block))
			let count = data.count
			_ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!) }
			data.withUnsafeBytes { bytes in
				for offset in stride(from: 0, to: count, by: 4) { values.append(bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)) }
			}
		}
		precondition(reader.status == .completed)
		return (Int(format.mChannelsPerFrame), values)
	}
}
