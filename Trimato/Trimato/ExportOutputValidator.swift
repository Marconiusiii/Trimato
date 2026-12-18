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

    static func validate(_ url: URL, duration: Double, video: Bool, audio: Bool) async throws {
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
		ExportReport.current?.event("Validated metadata seconds=\(report.duration) expected=\(duration) audio=\(report.hasAudio) video=\(report.videoStream != nil)")
        // Permit container rounding and encoder padding, but not a missing end.
        let tolerance = max(0.15, 2 / max(report.frameRate ?? 30, 1))
        guard duration.isFinite, duration > 0, report.duration.isFinite, report.duration > 0,
              abs(report.duration - duration) <= tolerance,
              !video || report.videoStream != nil,
              !audio || report.hasAudio,
              report.videoStream != nil || report.hasAudio else {
			throw ExportFailure.incomplete
        }
        try Task.checkCancellation()
    }
}
