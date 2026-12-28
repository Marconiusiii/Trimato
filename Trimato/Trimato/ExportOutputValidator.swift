import AVFoundation
import Foundation

nonisolated enum ExportOutputValidator {
	// Only race the final metadata check. The losing task is cancelled and
	// drained, including the probe process, before the staged output is released.
	static func inspect(_ url: URL, limit: Duration = .seconds(120)) async throws -> FFmpegMediaProbe.Report {
		try await withThrowingTaskGroup(of: FFmpegMediaProbe.Report.self) { group in
			group.addTask { try await FFmpegMediaProbe.inspect(url: url) }
			group.addTask {
				try await Task.sleep(for: limit, clock: .suspending)
				ExportReport.current?.event("Final media inspection deadline reached")
				throw ExportFailure.verificationTimeout
			}
			defer { group.cancelAll() }
			guard let result = try await group.next() else { throw CancellationError() }
			return result
		}
	}

	// Compare decoded PCM with the occupied timeline intervals, not the container
	// duration. Empty edits and intentional trailing silence do not require samples.
	struct AudioCoverage: Sendable {
		private let occupied: [CMTimeRange]
		private let tolerance: CMTime
		private var next = 0
		private(set) var through: CMTime
		private(set) var frames: Int64 = 0
		var expectedEnd: CMTime? { occupied.last?.end }

		init(tracks: [AVAssetTrack], range: CMTimeRange, rate: Double) async throws {
			guard rate.isFinite, rate >= 1, rate <= Double(Int32.max) else { throw ExportFailure.verification }
			var edits: [CMTimeRange] = []
			for track in tracks {
				let segments = try await track.load(.segments)
				if segments.isEmpty, !(track is AVCompositionTrack) {
					edits.append(try await track.load(.timeRange))
				}
				for segment in segments where !segment.isEmpty { edits.append(segment.timeMapping.target) }
			}
			var merged: [CMTimeRange] = []
			for edit in edits.sorted(by: { $0.start < $1.start }) {
				let part = CMTimeRangeGetIntersection(edit, otherRange: range)
				guard part.isValid, part.duration > .zero else { continue }
				if let last = merged.last, part.start <= last.end {
					merged[merged.count - 1] = CMTimeRange(start: last.start, end: max(last.end, part.end))
				} else { merged.append(part) }
			}
			occupied = merged
			through = range.start
			tolerance = CMTime(value: 1, timescale: CMTimeScale(rate.rounded()))
		}

		private mutating func checkGap(to position: CMTime) throws {
			guard position > through + tolerance else { return }
			while next < occupied.count, occupied[next].end <= through + tolerance { next += 1 }
			if next < occupied.count, occupied[next].start + tolerance < position {
				throw ExportFailure.shortSound
			}
		}

		mutating func accept(_ buffer: CMSampleBuffer) throws {
			let start = CMSampleBufferGetPresentationTimeStamp(buffer)
			let count = CMSampleBufferGetNumSamples(buffer)
			guard start.isNumeric, count > 0, let description = CMSampleBufferGetFormatDescription(buffer),
				let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
				pcm.mFormatID == kAudioFormatLinearPCM, pcm.mSampleRate > 0, pcm.mSampleRate <= Double(Int32.max)
				else { throw ExportFailure.verification }
			try checkGap(to: start)
			through = max(through, start + CMTime(value: Int64(count), timescale: CMTimeScale(pcm.mSampleRate.rounded())))
			frames += Int64(count)
		}

		mutating func finish() throws {
			guard let expectedEnd else { return }
			// The 96 to 48 kHz converter can round the last decoded block
			// short by eight frames. Permit sub-millisecond rounding only at
			// the endpoint, never for an empty read or a gap between buffers.
			guard frames > 0 else { throw ExportFailure.shortSound }
			if expectedEnd - through < CMTime(value: 1, timescale: 1000) { return }
			try checkGap(to: expectedEnd)
		}
	}

	// Track endings can differ intentionally, for example when sound continues
	// after the last picture. Compare each stream with its own timeline edits.
	struct Ends {
		let video: Double?
		let audio: Double?

		static func expected(in asset: AVAsset, range: CMTimeRange) async throws -> Ends {
			func last(_ type: AVMediaType) async throws -> Double? {
				var end: CMTime?
				for track in try await asset.loadTracks(withMediaType: type) {
					for segment in try await track.load(.segments) where !segment.isEmpty {
						let part = CMTimeRangeGetIntersection(segment.timeMapping.target, otherRange: range)
						guard part.isValid, part.duration > .zero else { continue }
						end = max(end ?? range.start, part.end)
					}
				}
				return end.map { ($0 - range.start).seconds }
			}
			return try await Ends(video: last(.video), audio: last(.audio))
		}
	}

	static func validate(_ url: URL, duration: Double, video: Bool, audio: Bool, ends: Ends? = nil,
		configuration: AudioProcessingFormat? = nil, format: ExportFormat? = nil,
		videoSettings: VideoExportSettings = .automatic, expectedSize: CGSize? = nil, projectFrameDuration: Double? = nil) async throws {
        try Task.checkCancellation()
		let report: FFmpegMediaProbe.Report
		do {
			report = try await inspect(url)
		} catch {
			try Task.checkCancellation()
			if error is CancellationError || error is ExportFailure || ExportFailure.storageMessage(error) != nil { throw error }
			ExportReport.current?.failure(error)
			throw ExportFailure.verification
		}
		try Task.checkCancellation()
		if let log = ExportReport.current {
			func start(_ stream: FFmpegMediaProbe.Report.Stream?) -> String {
				guard let value = Double(stream?.startTime ?? ""), value.isFinite else { return "unknown" }
				return String(value)
			}
			log.event("Output video start=\(start(report.videoStream)) audio start=\(start(report.audioStream)) rate=\(Int(report.audioStream?.sampleRate ?? "") ?? 0) channels=\(report.audioStream?.channels ?? 0)")
		}
		try verify(report, duration: duration, video: video, audio: audio, ends: ends)
		if video, let frame = projectFrameDuration, let end = report.videoStream?.endSeconds,
			end < (ends?.video ?? duration) - min(0.005, frame / 2) {
			ExportReport.current?.event("Verification failed: project picture ends before the last frame")
			throw ExportFailure.shortPicture
		}
		if video, let format, videoSettings != .automatic || format == .proRes4444 {
			guard let stream = report.videoStream else { throw ExportFailure.missingPicture }
			let codec = format.isHEVC ? "hevc" : (format.isProRes ? "prores" : "h264")
			guard stream.codecName == codec else { throw ExportFailure.videoConfiguration }
			if format == .proRes4444 {
				guard stream.codecTag == "ap4h", !videoSettings.transparency || report.hasAlpha else {
					throw ExportFailure.videoConfiguration
				}
			}
			if videoSettings.resolution > 0, let expectedSize, stream.displaySize != expectedSize {
				throw ExportFailure.videoConfiguration
			}
			if videoSettings.fps > 0 {
				guard let actual = report.frameRate, abs(actual - videoSettings.fps) <= max(0.01, 1.1 / duration)
					else { throw ExportFailure.videoConfiguration }
			}
			ExportReport.current?.event("Verified video \(stream.width ?? 0)x\(stream.height ?? 0) fps=\(report.frameRate ?? 0) bps=\(stream.bitRate ?? "unknown")")
		}
		if audio, let configuration, let format {
			let stream = report.audioStream
			let codec: String = switch format {
			case .m4aAppleLossless: "alac"
			case .flac: "flac"
			case .wav: "pcm_s16le"
			default: format.usesAAC ? "aac" : "pcm_s24le"
			}
			ExportReport.current?.event("Audio verification expected \(codec) \(configuration.channels)ch \(Int(configuration.sampleRate))Hz, measured bps=\(stream?.bitRate ?? "unknown")")
			guard stream?.codecName == codec, stream?.channels == configuration.channels,
				Double(stream?.sampleRate ?? "") == configuration.sampleRate else { throw ExportFailure.audioConfiguration }
		}
	}

	static func verify(_ report: FFmpegMediaProbe.Report, duration: Double, video: Bool, audio: Bool, ends: Ends?) throws {
		let picture = report.videoStream?.endSeconds
		let sound = report.audioStream?.endSeconds
		ExportReport.current?.verification(container: report.duration, expected: duration,
			picture: picture, sound: sound, expectedPicture: ends?.video, expectedSound: ends?.audio)
		func reject(_ reason: StaticString, _ error: ExportFailure) throws -> Never {
			ExportReport.current?.event("Verification failed: " + reason.description)
			throw error
		}
		guard duration.isFinite, duration > 0, report.duration.isFinite, report.duration > 0 else {
			try reject("invalid duration", .verification)
		}
		if video && report.videoStream == nil { try reject("missing video", ends == nil ? .incomplete : .missingPicture) }
		if audio && !report.hasAudio { try reject("missing audio", ends == nil ? .incomplete : .missingSound) }
		guard report.videoStream != nil || report.hasAudio else { try reject("no media", .incomplete) }
		let tolerance = max(0.15, 2 / max(report.frameRate ?? 30, 1))
		if report.duration < duration - tolerance { try reject("movie ended early", .incomplete) }
		if let ends {
			if let expected = ends.video, let picture, picture < expected - tolerance {
				try reject("video ended early", .shortPicture)
			}
			if let expected = ends.audio, let sound, sound < expected - tolerance {
				try reject("audio ended early", .shortSound)
			}
			if (picture ?? 0) > duration + tolerance || (sound ?? 0) > duration + tolerance {
				try reject("media extends past the export range", .tooLong)
			}
		}
		if report.duration > duration + tolerance {
			// Only allow a small container overhang with corroborating track
			// timings. Never relax the short-output check or accept extra media.
			guard let ends, duration >= 1, report.duration - duration <= 0.25,
				!video || (picture != nil && ends.video != nil),
				!audio || (sound != nil && ends.audio != nil),
				abs(max(picture ?? 0, sound ?? 0) - duration) <= tolerance else {
				try reject("movie extends past the export range", .tooLong)
			}
			ExportReport.current?.event("Accepted container padding with verified stream endings")
		}
		ExportReport.current?.event("Output verification passed")
	}
}
