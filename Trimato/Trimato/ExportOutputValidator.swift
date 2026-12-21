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

	static func validate(_ url: URL, duration: Double, video: Bool, audio: Bool, ends: Ends? = nil) async throws {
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
