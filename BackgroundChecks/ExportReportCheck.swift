import AppKit
import AVFoundation
@testable import Trimato

// Run stall, recover and render in separate processes in the same scratch directory.
@main struct ExportReportCheck {
	@MainActor static func main() async throws {
		precondition(NSApp == nil)
		let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
		let file = root.appendingPathComponent("test-report.txt")
		let mode = CommandLine.arguments[1]
		func capture(_ url: URL) async throws -> Data? {
			try await withCheckedThrowingContinuation { continuation in
				ExportReport.capture(file: url) { continuation.resume(with: $0) }
			}
		}
		let missing = try await capture(root.appendingPathComponent(UUID().uuidString))
		precondition(missing == nil)
		do {
			_ = try await capture(root)
			fatalError("A directory is not a report")
		} catch {}
		print("PASS: missing and unreadable reports are distinct")
		if mode == "reopen" {
			guard let report = try await capture(file) else { fatalError("No saved report") }
			let text = String(decoding: report, as: UTF8.self)
			precondition(text.contains("Result: Completed") && !text.contains("PRIVATE"))
			let copy = root.appendingPathComponent("Reopened Report.txt")
			try await ExportReportSave.write(report) { copy }
			let bytes = try Data(contentsOf: copy)
			precondition(bytes == report && NSApp == nil)
			print("PASS: fresh process retrieved the persisted report and saved an identical copy")
			return
		}
		if mode == "recover" {
			let data = await ExportReport.snapshot(file: file)
			let text = String(decoding: data ?? Data(), as: UTF8.self)
			precondition(text.contains("No measured change for 60s") && text.contains("90.000%"))
			precondition(text.contains("No final result recorded") && !text.contains("PRIVATE"))
			print("PASS: interrupted export recovered without private content")
			return
		}
		let source = root.appendingPathComponent("PRIVATE-\(UUID()).mp4")
		let output = root.appendingPathComponent("PRIVATE-\(UUID()).mov")
		let segment = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2)))
		let asset = MediaAssetRecord(name: "PRIVATE", originalPath: source.path, duration: ProjectTime(seconds: 2), naturalWidth: 640, naturalHeight: 360, frameRate: 30, hasAudio: true, sourceEdit: [segment], playbackMode: .nativePassthrough)
		var project = TrimatoProject(name: "PRIVATE")
		project.format = ProjectFormat(mode: .custom, width: 640, height: 360, frameRate: 30)
		project.media = [asset]
		project.tracks = [TimelineTrack(name: "PRIVATE", kind: .video, role: .primaryVideo, clips: [TimelineClip(assetID: asset.id, name: "PRIVATE", segments: [segment])]),
			TimelineTrack(name: "PRIVATE", kind: .audio, role: .primaryAudio, clips: [TimelineClip(assetID: asset.id, name: "PRIVATE", segments: [segment])])]
		func begin(_ format: ExportFormat) -> ExportReport {
			ExportReport(project: project, format: format, audio: .highQualityStereo, range: nil, destination: output,
				captions: .none, descriptions: false, chapters: false, file: file)
		}
		let error = NSError(domain: "PRIVATE", code: 123, userInfo: [NSLocalizedDescriptionKey: source.path, NSUnderlyingErrorKey: NSError(domain: "AVFoundationErrorDomain", code: -11800)])
		if mode == "stall" {
			let report = begin(.compactMP4)
			report.progress(0.9)
			report.failure(error)
			// Deliberately block this check's main thread, leaving no opportunity for orderly cleanup.
			sleep(67)
			_exit(0)
		}
		let failed = begin(.wav)
		failed.failure(error)
		failed.finish(.failed)
		let failure = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
		precondition(failure.contains("Result: Failed") && failure.contains("-11800") && !failure.contains("PRIVATE"))
		let destination = root.appendingPathComponent("Saved Report.txt")
		guard let captured = try await capture(file) else { fatalError("Missing failure report") }
		try await ExportReportSave.write(captured) {
			let cancelled = begin(.wav)
			cancelled.finish(.cancelled)
			_ = await cancelled.finalSnapshot()
			return destination
		}
		let saved = try Data(contentsOf: destination)
		precondition(saved == Data(failure.utf8))
		let cancel = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
		precondition(cancel.contains("Result: Cancelled") && !cancel.contains("-11800"))
		try await ExportReportSave.write(Data(cancel.utf8)) { nil }
		let unchanged = try Data(contentsOf: destination)
		precondition(unchanged == saved)
		do {
			try await ExportReportSave.write(captured) { root.appendingPathComponent("missing/report.txt") }
			fatalError("Invalid destination accepted")
		} catch {}
		try await ExportReportSave.write(Data(cancel.utf8)) { destination }
		let replacement = try Data(contentsOf: destination)
		precondition(replacement == Data(cancel.utf8))
		print("PASS: saved bytes, cancellation, write failure, retry and replacement")
		let pinned = await failed.finalSnapshot()
		precondition(pinned == Data(failure.utf8))
		print("PASS: failure report retained separately from the latest export, redaction and cancellation")
		_ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v","error","-nostdin","-f","lavfi","-i","color=c=blue:s=640x360:r=30:d=2","-f","lavfi","-i","sine=frequency=220:sample_rate=48000:duration=2","-c:v","h264_videotoolbox","-allow_sw","1","-c:a","aac","-ac","2",source.path])
		for format: ExportFormat in [.proRes422LT, .h264MP4, .wav] {
			let destination = root.appendingPathComponent("PRIVATE-\(UUID()).\(format.fileExtension)")
			let report = begin(format)
			try await ExportReport.$current.withValue(report) {
				try await ProjectExporter.export(project: project, mediaURLs: [asset.id: source], format: format,
					to: destination, audioMode: .highQualityStereo, progress: { report.progress($0) }, preserveHDR: false)
			}
			report.finish(.completed)
			let text = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
			precondition(text.contains("Result: Completed") && text.contains("Validating output") && text.contains("Saving output"))
			precondition(!text.contains("PRIVATE") && !text.contains(root.path))
			if format == .proRes422LT { precondition(text.contains("video=finished pts=") && text.contains("audio=finished pts=")) }
			print("PASS: \(format.rawValue) export and diagnostic stages")
		}
		precondition(NSApp == nil)
	}
}
