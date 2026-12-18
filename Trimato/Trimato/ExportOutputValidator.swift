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
				throw ProjectExporter.ExportError.encodingFailed("Checking the exported file took too long. Export to a folder on your Mac and try again.")
			}
			defer { group.cancelAll() }
			guard let result = try await group.next() else { throw CancellationError() }
			return result
		}
	}

    static func validate(_ url: URL, duration: Double, video: Bool, audio: Bool) async throws {
        try Task.checkCancellation()
		let report = try await inspect(url)
		ExportReport.current?.event("Validated metadata seconds=\(report.duration) expected=\(duration) audio=\(report.hasAudio) video=\(report.videoStream != nil)")
        // Permit container rounding and encoder padding, but not a missing end.
        let tolerance = max(0.15, 2 / max(report.frameRate ?? 30, 1))
        guard duration.isFinite, duration > 0, report.duration.isFinite, report.duration > 0,
              abs(report.duration - duration) <= tolerance,
              !video || report.videoStream != nil,
              !audio || report.hasAudio,
              report.videoStream != nil || report.hasAudio else {
            throw ProjectExporter.ExportError.encodingFailed(
                "The completed media did not contain the expected duration or tracks. The destination has not been replaced.")
        }
        try Task.checkCancellation()
    }
}
