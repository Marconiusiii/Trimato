import AppKit
import AVFoundation
@testable import Trimato

// Run against Debug products without creating windows or speaking announcements.
@main struct ExportFailureCheck {
	@MainActor static func main() async throws {
		precondition(NSApp == nil)
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let output = root.appendingPathComponent("PRIVATE.mov")
		let file = root.appendingPathComponent("report.txt")
		func begin() -> ExportReport {
			ExportReport(project: TrimatoProject(name: "PRIVATE"), format: .h264MP4, audio: .highQualityStereo,
				range: nil, destination: output, captions: .none, descriptions: false, chapters: false, file: file)
		}
		let unknown = NSError(domain: NSOSStatusErrorDomain, code: -12780, userInfo: [NSLocalizedDescriptionKey: "PRIVATE -12780"])
		let invalid = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.invalidVideoComposition.rawValue)
		let full = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
			userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
		let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
		let disconnected = NSError(domain: NSPOSIXErrorDomain, code: Int(ENODEV))
		let original = begin()
		let explanation = ExportFailure.message(ExportFailure.audioConfiguration, context: .project)
		precondition(explanation.contains("sample rate"))
		// Reject a real missing destination without exposing a filesystem path.
		let staged = root.appendingPathComponent("staged.mov")
		try Data([1,2,3]).write(to: staged)
		do {
			try ExportFileCommit.commit(staged, to: root.appendingPathComponent("missing/PRIVATE.mov"))
			preconditionFailure("Missing destination accepted")
		} catch {
			let explanation = ExportFailure.message(error, context: .project, report: original)
			precondition(explanation.contains("folder") && !explanation.contains("PRIVATE"), explanation)
		}
		do {
			try ExportFileCommit.protectSources([staged], destination: staged)
			preconditionFailure("Allowed replacement of original")
		} catch {
			precondition(ExportFailure.message(error, context: .clip).contains("different filename"))
		}
		let cases: [(Error, String)] = [
			(ExportFailure.shortPicture, "video ended too soon"), (ExportFailure.shortSound, "audio ended too soon"),
			(ExportFailure.missingPicture, "no video"), (ExportFailure.missingSound, "no audio"),
			(ExportFailure.tooLong, "longer than expected"),
			(ProjectRenderMediaError.insufficientDiskSpace, "Free up space"),
			(MediaCacheError.insufficientDiskSpace, "Free up space"),
			(ExportFailure.verificationTimeout, "different folder"),
			(ProjectExporter.ExportError.encodingFailed("PRIVATE -11841"), "shorter section"),
			(full, "Free up space"), (denied, "Choose a folder"), (disconnected, "drive is connected"),
			(invalid, "shorter section"), (ProjectCompositionError.missingMedia("Interview"), "Relink Media"),
			(ProjectCompositionError.audioProcessingFailed(clip: "Intro", track: "Music", detail: "PRIVATE"), "Intro"),
			(SpatialAudioError.invalidMovie, "High-quality Stereo"), (ExportFailure.tooLoud, "Lower"),
			(ExportFailure.incomplete, "shorter section"), (ExportFailure.stalled, "Save Export Report"),
			(ProjectExporter.ExportError.noAudio, "contains audio"), (ClipExportError.unsupportedFileType, "different format"),
			(ExportFailure.verification, "different folder"), (unknown, "Save Export Report")
		]
		for (error, expected) in cases {
			let message = ExportFailure.message(error, context: .project, report: original)
			precondition(message.contains(expected), "Expected \(expected) in \(message)")
			for forbidden in ["PRIVATE", "-12780", "-11841", "AVFoundation", "OSStatus", "FFmpeg"] {
				precondition(!message.contains(forbidden))
			}
		}
		let retry = ExportFailure.message(ExportFailure.stalled, context: .project, report: original, retryFormat: .h264MP4)
		precondition(retry.contains(ExportFormat.h264MP4.title) && retry.contains("Before you retry"))
		precondition(!ExportFailure.message(ExportFailure.stalled, context: .project, report: original).contains(ExportFormat.h264MP4.title))
		let twice = ExportFailure.message(ExportFailure.retryStalled, context: .project, report: original)
		precondition(twice.contains("Save Export Report") && twice.contains("shorter section"))
		precondition(!ExportFailure.message(ExportFailure.retryStalled, context: .project).contains("Save Export Report"))
		original.failure(invalid)
		original.failure(unknown)
		original.finish(.failed)
		let text = String(decoding: await ExportReport.snapshot(file: file) ?? Data(), as: UTF8.self)
		precondition(text.contains("-11841") && text.contains("-12780") && !text.contains("PRIVATE"))
		let current = begin()
		precondition(!ExportFailure.message(unknown, context: .project, report: original).contains("Report"))
		precondition(!ExportFailure.message(unknown, context: .clip, report: current).contains("Report"))
		precondition(!ExportFailure.message(unknown, context: .project).contains("Report"))
		precondition(ExportFailure.message(unknown, context: .web, report: current).contains("Save Export Report"))
		current.finish(.failed)
		_ = await ExportReport.snapshot(file: file)
		print("PASS: storage, source, media and format failures, report ownership and code redaction")
		let partial = ExportFailure.partial(filename: "Film.mov", remaining: [.captions, .descriptions], error: denied)
		precondition(partial.contains("Film.mov") && partial.contains("Export Captions") && partial.contains("Export Description Transcript") && !partial.contains("Chapters"))
		let chapters = ExportFailure.partial(filename: "Film.mov", remaining: [.chapters], error: CancellationError())
		precondition(chapters.contains("Export YouTube Chapters") && !chapters.contains("Export Captions"))
		print("PASS: partial exports name only remaining files and their recovery commands")
		var announcements = [String]()
		for ownsMessage in [true, false] {
			let operation = OperationProgress(title: "Export", progress: 0.9, presentsFailureMessage: ownsMessage)
			let session = OperationProgressWindowSession(operation: operation, postsAnnouncements: false,
				announcementHandler: { announcements.append(String($0.characters)) })
			session.finish(outcome: .failed, dismissed: {})
			precondition(announcements.count == (ownsMessage ? 0 : 1))
		}
		var retrySpeech = [String]()
		var operation = OperationProgress(title: "Exporting Project", progress: 0.9, offersExportReport: true)
		let session = OperationProgressWindowSession(operation: operation, postsAnnouncements: false,
			announcementHandler: { retrySpeech.append(String($0.characters)) })
		operation.progress = 0
		operation.detail = "Retrying export"
		for value in [0.0, 0.0, 0.04, 0.1, 0.11, 0.2, 0.9] {
			operation.progress = value
			session.update(operation)
		}
		precondition(retrySpeech == ["Retrying export", "10 percent.", "20 percent.", "90 percent."])
		print("PASS: one retry status and restarted milestones in the original progress session")
		let project = ProjectPresentedError.export(title: "Export Failed", message: "Details")
		let clip = ApplicationMessageDescriptor(title: ExportFailureTitle(text: "Clip"), message: "Details")
		precondition(project.initialFocus == .message && clip.initialFocus == .message)
		precondition(ApplicationMessageDescriptor(title: "Other", message: "Other").initialFocus == .button)
		precondition(NSApp == nil)
		print("PASS: dedicated export errors suppress redundant speech and use message-first presentation")
	}
}
