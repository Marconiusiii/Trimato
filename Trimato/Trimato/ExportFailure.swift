import AVFoundation
import Foundation

/// Only app-authored instructions belong in the error window. System errors
/// retain their original domains and codes until the report has recorded them.
nonisolated enum ExportFailure: LocalizedError {
	case stalled
	case retryStalled
	case incomplete, missingPicture, missingSound, shortPicture, shortSound, tooLong
	case verification
	case verificationTimeout
	case invalidTimeline
	case unreadable
	case cannotEncode
	case videoConfiguration
	case audioConfiguration
	case tooLoud

	enum Context {
		case project, web, clip, waveform, frame, captions, transcript
	}

	var errorDescription: String? { Self.message(self, context: .clip) }

	static func offline(_ name: String?) -> String {
		let source = name.map { "the original file for \"\($0)\"" } ?? "an original file"
		return "Trimato couldn't find \(source). In Project Source, select the offline item and choose Relink Media to locate the original file."
	}

	static func message(_ error: Error, context: Context, report: ExportReport? = nil, retryFormat: ExportFormat? = nil) -> String {
		let project = context == .project || context == .web
		let canReport = project && report?.isLatest == true
		let support = "Choose Save Export Report from the Help menu and send the report to support."
		let followUp = canReport ? " If this happens again, choose Save Export Report from the Help menu and send the report to support." : ""
		let retry = context == .web ? "Try Export Project and choose a different video format." : "Choose a different format in the Export window and try again."
		let checkSection = project
			? (canReport ? "Choose Save Export Report from the Help menu before starting another export. " : "") + "Export a shorter section to narrow down where the problem occurs."
			: retry
		let read = project
			? "Trimato couldn't read the source media. Check that the drive containing your files is connected and that the original files open on your Mac."
			: "Trimato couldn't read the original file. Check that it opens on your Mac, then reopen it in Trimato."
		if error is ProjectRenderMediaError || error is MediaCacheError {
			return "Trimato needs more space to prepare the media. Free up space on your Mac and try again."
		}
		if error is MediaFileHandlingError {
			return "Choose a different filename or folder so the export won't replace an original file."
		}
		if let reason = storageMessage(error) { return reason }
		if let failure = error as? ExportFailure {
			switch failure {
			case .retryStalled:
				let save = canReport ? "Choose Save Export Report from the Help menu before starting another export. " : ""
				return "Trimato tried twice to export the video, but both attempts stopped making progress. " + save + "Try exporting a shorter section to find where the export stops."
			case .stalled:
				let save = canReport ? "Before you retry, choose Save Export Report from the Help menu. " : ""
				let next = retryFormat.map { "Try exporting again with \($0.title)." } ?? (project ? "Export a shorter section to narrow down where the problem occurs." : retry)
				return "Trimato stopped processing the media. " + save + next
			case .incomplete: return "Part of the export was missing. " + checkSection
			case .missingPicture: return "The exported movie has no video. " + checkSection
			case .missingSound: return "The exported file has no audio. " + checkSection
			case .shortPicture: return "The video ended too soon. " + checkSection
			case .shortSound: return "The audio ended too soon. " + checkSection
			case .tooLong: return "The exported file was longer than expected. " + checkSection
			case .verificationTimeout: return "Checking the exported file took too long. Try exporting to a different folder on your Mac." + followUp
			case .verification: return "Trimato couldn't check the exported file. Try exporting to a different folder on your Mac." + followUp
			case .invalidTimeline: return "The video timeline could not be prepared. Try exporting a shorter section to find the problem clip." + followUp
			case .unreadable: return read
			case .videoConfiguration: return "Trimato couldn’t export this video size or frame rate. Choose a lower resolution or frame rate in Video settings."
			case .audioConfiguration: return "Trimato couldn't use these audio settings. Choose a different sample rate or audio quality and export again."
			case .cannotEncode: return "Trimato couldn't finish creating the file. " + checkSection
			case .tooLoud: return "The audio is too loud to export without distortion. Lower the clip or master volume and try again."
			}
		}
		if let caption = error as? CaptionFileError {
			if case .invalidCue(let detail) = caption, context != .transcript { return detail }
			return context == .transcript
				? "Check the text and timing of each description, then export the transcript again."
				: "Check the text and timing of each caption, then export the captions again."
		}
		if let problem = error as? ProjectCompositionError {
			switch problem {
			case .missingMedia(let name): return offline(name)
			case .missingVideo(let name): return "Trimato couldn't read the video in \"\(name)\". Check that the original file plays on your Mac, then use Relink Media in Project Source."
			case .audioProcessingFailed(let clip, let track, _), .audioInsertionFailed(let clip, let track, _):
				return "Trimato couldn't use the audio from \"\(clip)\" on \"\(track)\". Check that the clip plays, then try exporting that section on its own."
			case .emptyTimeline: return "Add a clip to the timeline before exporting."
			case .unresolvedFormat: return "Add a video clip or choose the project's video dimensions before exporting."
			case .cannotCreateTrack: return "Trimato couldn't prepare the tracks. Reopen the project and try again." + followUp
			}
		}
		if let transition = error as? ProjectTransitionRenderError {
			return "Trimato couldn't prepare the \(transition.transitionName) transition. Check that both clips play and try a shorter transition."
		}
		if let problem = error as? ProjectExporter.ExportError {
			switch problem {
			case .incompatibleFormat(let format): return "Trimato can't export this media as \(format). " + retry
			case .noAudio: return "The selection has no audio. Choose a section that contains audio and try again."
			case .encodingFailed:
				return "Trimato couldn't finish encoding the video. " + checkSection
			}
		}
		if error is ProjectExporter.ExportRangeError || error is ChapterFileCodec.ValidationError || error is ClipExportError {
			return error.localizedDescription
		}
		if error is SpatialAudioError {
			if context == .web { return "Trimato couldn't prepare the audio for web video. Try Export Project and choose High-quality Stereo." }
			return "Trimato couldn't preserve the spatial audio. To export in stereo, choose High-quality Stereo in the Export window." + followUp
		}
		if let source = error as? MediaSourceError {
			switch source {
			case .protectedContent: return "This file is protected. Choose an unprotected copy for editing."
			case .bundledToolsMissing: return "Trimato is missing a component needed for export. Reinstall Trimato and try again."
			case .unsupportedHDR, .unsupportedAlpha: return "This format can't preserve the original picture. " + retry
			default: return read
			}
		}
		if let waveform = error as? WaveformImageExporter.ExportError {
			switch waveform {
			case .noAudio: return "Choose a section that contains audio before exporting a waveform."
			case .cannotEncode: return "Trimato couldn't create the waveform image. Try the other image format."
			}
		}
		if let av = error as? AVError {
			switch av.code {
			case .invalidVideoComposition: return message(ExportFailure.invalidTimeline, context: context, report: report)
			case .fileFormatNotRecognized, .fileFailedToParse, .decodeFailed, .decoderNotFound: return read
			case .encoderNotFound, .encoderTemporarilyUnavailable: return message(ExportFailure.cannotEncode, context: context, report: report)
			default: break
			}
		}
		switch context {
		case .project, .web:
			return "Trimato couldn't finish the export. " + (canReport ? support : "Check that the source files are available, then reopen the project and try again.")
		case .clip: return "Trimato couldn't export this clip. " + retry
		case .frame: return "Trimato couldn't save this frame. Choose another frame and try again."
		case .waveform: return "Trimato couldn't export the waveform. Choose a shorter section of audio and try again."
		case .captions: return "Choose a section with captions and export the captions to a different folder."
		case .transcript: return "Choose a section with descriptions and export the transcript to a different folder."
		}
	}

	static func storageMessage(_ error: Error) -> String? {
		var next: NSError? = error as NSError
		for _ in 0..<5 {
			guard let e = next else { break }
			switch (e.domain, e.code) {
			case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)),
				 (NSPOSIXErrorDomain, Int(EDQUOT)), (AVFoundationErrorDomain, AVError.Code.diskFull.rawValue):
				return "There isn't enough space to finish the export. Free up space on your Mac or the drive you're exporting to, then try again."
			case (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSCocoaErrorDomain, NSFileWriteVolumeReadOnlyError),
				 (NSPOSIXErrorDomain, Int(EROFS)):
				return "Trimato can't write to this folder. Choose a folder where you can save files."
			case (NSCocoaErrorDomain, NSFileReadNoPermissionError):
				return "Trimato doesn't have permission to read a source file. Open the original file again to allow access."
			case (NSCocoaErrorDomain, NSFileWriteFileExistsError), (NSCocoaErrorDomain, NSFileWriteInvalidFileNameError):
				return "Trimato couldn't save the file with this name. Choose a different name or folder."
			case (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSPOSIXErrorDomain, Int(ENOENT)):
				return "Trimato couldn't find a file or folder needed for export. Check that your drives are connected and choose an available folder."
			case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
				return "Trimato couldn't access a file or folder. Check that you can open the original files and save to the selected folder."
			case (NSCocoaErrorDomain, NSFileWriteUnknownError), (NSPOSIXErrorDomain, Int(ENODEV)):
				if e.userInfo[NSUnderlyingErrorKey] == nil {
					return "Trimato couldn't save the file. Check that the drive is connected or choose a different folder."
				}
			default: break
			}
			next = e.userInfo[NSUnderlyingErrorKey] as? NSError
		}
		return nil
	}

	enum Companion: String {
		case chapters = "chapters"
		case captions = "captions"
		case descriptions = "description transcript"

		var action: String {
			switch self {
			case .chapters: return "Export the project under a new name with Export YouTube Chapters selected."
			case .captions: return "Choose Export Captions from the Captions submenu in the Timeline menu."
			case .descriptions: return "Choose Export Description Transcript from the Timeline menu."
			}
		}
	}

	static func partial(filename: String, remaining: [Companion], error: Error) -> String {
		let names = remaining.map { "the " + $0.rawValue }.formatted(.list(type: .and))
		let recovery = remaining.map(\.action).joined(separator: " ")
		let reason = storageMessage(error).map { " " + $0 } ?? ""
		return "Trimato saved \"\(filename)\". You still need to save \(names)." + reason + " " + recovery
	}
}
