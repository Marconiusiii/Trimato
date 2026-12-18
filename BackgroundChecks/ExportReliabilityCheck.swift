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
		for attempt in 1...3 {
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
			if format == .compactMP4 {
				guard summary.contains("audio=finished"), summary.contains("video=finished") else { throw Failure.unexpected }
			} else {
				guard summary.contains("Encoding with AVAssetExportSession") else { throw Failure.unexpected }
			}
			try await ExportOutputValidator.validate(existing, duration: 840, video: true, audio: true)
			print("PASS: 14-minute four-track export")
		}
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
