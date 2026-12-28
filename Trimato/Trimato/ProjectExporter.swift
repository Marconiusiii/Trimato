import AVFoundation
import VideoToolbox
import Foundation
import os

enum ProjectExporter {
    nonisolated enum ExportError: LocalizedError {
        case incompatibleFormat(String)
        case noAudio
        case encodingFailed(String)

        var errorDescription: String? {
            switch self {
            case .incompatibleFormat(let format):
                "Trimato cannot create this export as \(format)."
            case .noAudio:
                "The selected export does not contain audio."
            case .encodingFailed(let detail):
                "Trimato could not create the selected file. \(detail)"
            }
        }
    }

    nonisolated enum ExportRangeError: LocalizedError, Equatable {
        case invalidRange

        var errorDescription: String? {
            "Set both In and Out, with In earlier than Out and within the project duration, or clear both markers."
        }
    }

    /// Validate the exact interval that the encoder will read, before creating output.
    nonisolated static func validateVideoExport(
        asset: AVAsset, composition: AVVideoComposition, range: CMTimeRange
    ) async throws {
        guard range.isValid, range.start.isNumeric, range.duration.isNumeric,
              range.start >= .zero, range.duration > .zero else { throw ExportRangeError.invalidRange }
        let valid = try await composition.isValid(for: asset, timeRange: range, validationDelegate: nil)
        guard valid else {
			throw NSError(domain: AVFoundationErrorDomain, code: AVError.Code.invalidVideoComposition.rawValue)
        }
    }

    static func export(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        timeRange: ProjectTimeRange? = nil,
        format: ExportFormat = .h264MP4,
        to outputURL: URL,
		audioMode: ExportAudioMode = .preserveSpatial,
		settings: AudioExportSettings = .automatic,
		video: VideoExportSettings = .automatic,
		onRetry: (@MainActor @Sendable () -> Void)? = nil,
        progress: @escaping @MainActor @Sendable (Double) -> Void,
        preserveHDR: Bool = AppPreferences.preserveHDR(),
		webOptimized: Bool = false,
		nativeStallLimit: Duration = .seconds(300),
		output: ProjectTrackExport = .movie
	) async throws {
		do {
			try await exportAttempt(project: project, mediaURLs: mediaURLs, timeRange: timeRange,
				format: format, to: outputURL, audioMode: audioMode, settings: settings.applicable(to: format), video: video.applicable(to: format), progress: progress,
				preserveHDR: preserveHDR, forceWriter: webOptimized && format == .h264MP4, nativeStallLimit: nativeStallLimit, output: output)
		} catch is ShortNativePicture {
			try Task.checkCancellation()
			ExportReport.current?.event("Native picture ended early. Retrying the same format on the project frame clock")
			progress(0)
			onRetry?()
			try await exportAttempt(project: project, mediaURLs: mediaURLs, timeRange: timeRange, format: format,
				to: outputURL, audioMode: audioMode, settings: settings.applicable(to: format),
				video: video.applicable(to: format), progress: progress, preserveHDR: preserveHDR,
				forceWriter: true, nativeStallLimit: nativeStallLimit, output: output)
		} catch ExportFailure.stalled where format == .h264MP4 && !webOptimized && settings == .automatic && video == .automatic {
			try Task.checkCancellation()
			// Rebuild from the originals so the audio processors and video
			// compositor start cleanly after requesting cancellation.
			ExportReport.current?.event("Retrying broad compatibility MP4 with independent audio and video readers")
			progress(0)
			onRetry?()
			do {
				try await exportAttempt(project: project, mediaURLs: mediaURLs, timeRange: timeRange,
					format: format, to: outputURL, audioMode: audioMode, settings: settings.applicable(to: format), video: video.applicable(to: format), progress: progress,
					preserveHDR: preserveHDR, forceWriter: true, nativeStallLimit: nativeStallLimit, output: output)
				ExportReport.current?.event("Broad compatibility MP4 retry completed")
			} catch ExportFailure.stalled {
				try Task.checkCancellation()
				throw ExportFailure.retryStalled
			}
		}
	}

	private struct ShortNativePicture: Error {}

	private static func verifyNativePicture(_ url: URL, result: AVAsset, composition: AVVideoComposition?,
		range: CMTimeRange, audio: Bool) async throws {
		let ends = try await ExportOutputValidator.Ends.expected(in: result, range: range)
		do {
			try await ExportOutputValidator.validate(url, duration: range.duration.seconds, video: true, audio: audio,
				ends: ends, projectFrameDuration: composition?.frameDuration.seconds)
		} catch ExportFailure.shortPicture {
			throw ShortNativePicture()
		}
	}

	private static func exportAttempt(
		project: TrimatoProject, mediaURLs: [UUID: URL], timeRange: ProjectTimeRange?,
		format: ExportFormat, to outputURL: URL, audioMode: ExportAudioMode, settings: AudioExportSettings, video: VideoExportSettings,
		progress: @escaping @MainActor @Sendable (Double) -> Void,
		preserveHDR: Bool, forceWriter: Bool, nativeStallLimit: Duration, output: ProjectTrackExport
	) async throws {
		try Task.checkCancellation()
		try ExportFileCommit.protectSources(Array(mediaURLs.values), destination: outputURL)
		ExportReport.current?.stage("Building project composition")
		let snapshot = try output.snapshot(project)
		let result = try await ProjectCompositionBuilder.build(
			project: snapshot,
            mediaURLs: mediaURLs,
            purpose: .finalExport,
			progress: { [report = ExportReport.current] value in report?.preparation(value) },
			preserveHDR: (video.preserveHDR ?? preserveHDR) && (format.isAudioOnly || format.supportsHDR),
			audioMode: output == .movie ? audioMode : .highQualityStereo,
			exportTimeline: output == .movie ? nil : project
		)
		if settings != .automatic {
			ExportReport.current?.event("Audio choice=\(settings.quality.rawValue) channels=\(settings.channels.rawValue) sample rate=\(settings.sampleRate) kbps=\(settings.kbps)")
		}
		let inputs = ExportTemporaryFiles(result.temporaryMediaURLs)
		defer { withExtendedLifetime(inputs) {} }
        let validatedRange = try validatedTimeRange(timeRange, projectDuration: project.duration)
        let fullRange = CMTimeRange(start: .zero, duration: project.duration.cmTime)
        let exportRange = validatedRange?.cmTimeRange ?? fullRange

		ExportReport.current?.event("Preserve HDR=\(preserveHDR) spatial audio=\(result.spatialAudio != nil)")
        if let spatial = result.spatialAudio {
            try spatial.validate(format: format)
            // Render only picture. The original encoded audio is attached afterwards.
            for track in result.composition.tracks(withMediaType: .audio) { result.composition.removeTrack(track) }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
			let picture = ExportTemporaryFiles([temporary])
			defer { withExtendedLifetime(picture) {} }
            let policy: VideoColorPolicy = result.videoComposition?.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG ? .hlg : .sdr
            try policy.validate(format: format)
			if format == .h264QuickTime && video == .automatic && !forceWriter {
                guard let session = AVAssetExportSession(asset: result.composition, presetName: AVAssetExportPresetHighestQuality) else {
                    throw ExportError.incompatibleFormat(format.title)
                }
                guard let video = result.videoComposition else { throw ExportError.incompatibleFormat(format.title) }
                try await validateVideoExport(asset: result.composition, composition: video, range: fullRange)
                session.videoComposition = video
                session.timeRange = fullRange
				ExportReport.current?.stage("Rendering picture with AVAssetExportSession")
				try await monitoredExport(session, to: temporary, as: .mov, limit: nativeStallLimit, keeping: [inputs, picture])
				try await verifyNativePicture(temporary, result: result.composition, composition: video, range: fullRange, audio: false)
            } else {
                try await CustomMovieExporter.export(asset: result.composition, videoComposition: result.videoComposition,
					audioMix: nil, timeRange: fullRange, format: format, to: temporary, video: video, projectTiming: true, progress: { progress($0 * 0.9) })
            }
            try Task.checkCancellation()
			ExportReport.current?.stage("Attaching spatial audio")
            try await spatial.export(video: AVURLAsset(url: temporary), range: exportRange,
                                     to: outputURL, progress: { progress(0.9 + $0 * 0.1) })
            return
        }

        let colorPolicy: VideoColorPolicy = result.videoComposition?.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG ? .hlg : .sdr
        try colorPolicy.validate(format: format)

        if format.isAudioOnly {
			let tail = try await includeTrailingSilence(in: result.composition, range: exportRange)
			defer { if let tail { try? FileManager.default.removeItem(at: tail) } }
            try await AudioOnlyExporter.export(
                asset: result.composition,
                audioMix: result.audioMix,
				timeRange: exportRange,
                format: format,
				to: outputURL, settings: settings,
                progress: progress
            )
            return
        }

        guard project.hasTimelineVideo, result.videoComposition != nil else {
            throw ExportError.incompatibleFormat(format.title)
        }

		if video != .automatic || settings != .automatic || forceWriter || format.requiresCustomVideoWriter || (colorPolicy == .hlg && [.hevcMP4, .hevcMovie].contains(format)) {
            try await CustomMovieExporter.export(
                asset: result.composition,
                videoComposition: result.videoComposition,
                audioMix: result.audioMix,
				timeRange: exportRange,
				format: format,
				to: outputURL, settings: settings, video: video, projectTiming: true,
                progress: progress
            )
            return
        }

        guard let preset = format.exportPreset, let fileType = format.fileType,
              let session = AVAssetExportSession(asset: result.composition, presetName: preset) else {
            throw ExportError.incompatibleFormat(format.title)
        }
        guard session.supportedFileTypes.contains(fileType) else {
            throw ExportError.incompatibleFormat(format.title)
        }
        if let video = result.videoComposition {
            try await validateVideoExport(asset: result.composition, composition: video, range: exportRange)
            session.videoComposition = video
        }
        session.audioMix = result.audioMix
		// Local exports can write directly to staging. Web delivery uses the web writer.
		session.shouldOptimizeForNetworkUse = false
        session.timeRange = exportRange

        let temporaryDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: outputURL,
            create: true
        )
		let staged = ExportTemporaryFiles([temporaryDirectory])
		defer { withExtendedLifetime(staged) {} }
        let temporaryURL = temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.fileExtension)

		do {
			ExportReport.current?.stage("Encoding with AVAssetExportSession")
			try await monitoredExport(session, to: temporaryURL, as: fileType, limit: nativeStallLimit,
				keeping: [inputs, staged], progress: progress)
		} catch {
			try Task.checkCancellation()
			throw error
		}
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
		try await verifyNativePicture(temporaryURL, result: result.composition, composition: result.videoComposition,
			range: exportRange, audio: !result.composition.tracks(withMediaType: .audio).isEmpty)
		ExportReport.current?.stage("Saving output")
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        progress(1)
    }

	// AVAssetReaderAudioMixOutput omits empty edits after the last sound.
	// A short silent block at the end anchors the gap without rendering a
	// potentially hours-long temporary track or changing the saved project.
	@concurrent
	private static func includeTrailingSilence(in composition: AVMutableComposition, range: CMTimeRange) async throws -> URL? {
		let tracks = try await AudioProcessingFormat.exportTracks(in: composition)
		guard !tracks.isEmpty else { return nil }
		var lastSound = range.start
		for track in tracks {
			for segment in try await track.load(.segments) where !segment.isEmpty {
				let interval = segment.timeMapping.target
				if interval.start < range.end { lastSound = max(lastSound, interval.end) }
			}
		}
		guard lastSound < range.end else { return nil }
		let audio = try await AudioProcessingFormat.inspect(tracks: tracks, stereoMix: false)
		let rate = CMTimeScale(audio.sampleRate.rounded())
		let gap = CMTimeConvertScale(range.end - lastSound, timescale: rate, method: .roundTowardZero)
		guard gap.value > 0 else { return nil }
		let frames = AVAudioFrameCount(min(4096, gap.value))
		guard let format = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate, channels: AVAudioChannelCount(audio.channels)),
			  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
			  let channels = buffer.floatChannelData else { throw AudioProcessingError.unsupportedFormat }
		buffer.frameLength = frames
		for channel in 0..<audio.channels { channels[channel].update(repeating: 0, count: Int(frames)) }
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
		do {
			var settings = format.settings
			settings[AVLinearPCMIsNonInterleaved] = false
			try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
			let source = AVURLAsset(url: url)
			guard let sound = try await source.loadTracks(withMediaType: .audio).first,
				  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
			else { throw AudioProcessingError.unsupportedFormat }
			let duration = CMTime(value: Int64(frames), timescale: rate)
			try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sound, at: range.end - duration)
			return url
		} catch {
			try? FileManager.default.removeItem(at: url)
			throw error
		}
	}

	// A cancelled native session may return late. It only owns private staging
	// files. Only the caller can validate and commit a completed movie.
	nonisolated static func monitoredExport(_ session: AVAssetExportSession, to url: URL,
		as type: AVFileType, limit: Duration, keeping files: [ExportTemporaryFiles] = [],
		progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws {
		try Task.checkCancellation()
		let report = ExportReport.current
		report?.event("Native network optimization=\(session.shouldOptimizeForNetworkUse)")
		let file = ExportFileObservation()
		// A network-optimized export may leave its staged movie empty while
		// it writes working files. Observe only this session's local directory.
		let manager = FileManager.default
		let scratch = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let created = (try? manager.createDirectory(at: scratch, withIntermediateDirectories: false)) != nil
		if created { session.directoryForTemporaryFiles = scratch }
		let timer = file.start(url, scratch: created ? scratch : nil)
		let (completion, signal) = AsyncThrowingStream<Void, Error>.makeStream()
		let encoding = Task.detached(priority: .userInitiated) {
			defer {
				withExtendedLifetime(files) {}
				if created { try? manager.removeItem(at: scratch) }
			}
			do {
				try Task.checkCancellation()
				try await session.export(to: url, as: type)
				signal.finish()
			} catch {
				signal.finish(throwing: error)
			}
		}
		// Keep native property reads off both the UI and the deadline task.
		let latest = OSAllocatedUnfairLock(initialState: (Float.zero, AVAssetExportSession.Status.unknown))
		let observer = Task.detached(priority: .utility) {
			while !Task.isCancelled {
				let sample = (session.progress, session.status)
				latest.withLock { $0 = sample }
				if let progress {
					await MainActor.run {
						guard !Task.isCancelled else { return }
						progress(min(Double(sample.0), 0.99))
					}
				}
				try await Task.sleep(for: .milliseconds(200))
			}
		}
		let monitor = Task.detached(priority: .utility) {
			var activity = NativeExportActivity(limit: limit)
			while !Task.isCancelled {
				let (progress, status) = latest.withLock { $0 }
				let bytes = file.bytes
				guard !Task.isCancelled else { return }
				report?.nativeSample(progress: progress, state: status, bytes: bytes)
				if activity.stalled(progress: progress, status: status, bytes: bytes) {
					report?.event("Native session stopped advancing for \(limit.components.seconds)s")
					signal.finish(throwing: ExportFailure.stalled)
					return
				}
				try await Task.sleep(for: .seconds(2), clock: .suspending)
			}
		}
		defer {
			timer.cancel()
			observer.cancel()
			monitor.cancel()
			// Task cancellation handlers may themselves wait inside AVFoundation.
			Task.detached(priority: .userInitiated) { encoding.cancel() }
		}
		var iterator = completion.makeAsyncIterator()
		_ = try await iterator.next()
		try Task.checkCancellation()
		report?.event("Native session completed")
	}

	nonisolated static func failureDetail(for error: Error) -> String {
		ExportFailure.message(error, context: .clip)
	}

	nonisolated static func userFacingMessage(for error: Error) -> String {
		failureDetail(for: error)
	}

    nonisolated static func validatedTimeRange(
        _ timeRange: ProjectTimeRange?,
        projectDuration: ProjectTime
    ) throws -> ProjectTimeRange? {
        guard let timeRange else { return nil }
        guard timeRange.isValid, timeRange.end <= projectDuration else {
            throw ExportRangeError.invalidRange
        }
        return timeRange
    }
}

/// Staged media must outlive both the client and the native encoder. Never
/// include a source URL or the user's chosen destination in this list.
nonisolated final class ExportTemporaryFiles: Sendable {
	private let urls: [URL]
	init(_ urls: [URL]) { self.urls = urls }
	deinit {
		for url in urls { try? FileManager.default.removeItem(at: url) }
	}
}

nonisolated enum CustomMovieExporter {
    @concurrent
    static func export(
        asset: AVAsset,
        videoComposition: AVVideoComposition?,
        audioMix: AVAudioMix?,
        timeRange: CMTimeRange?,
        format: ExportFormat,
        to outputURL: URL,
		settings: AudioExportSettings = .automatic,
		video: VideoExportSettings = .automatic,
		projectTiming: Bool = false,
        progress: @escaping @MainActor @Sendable (Double) -> Void,
        preserveAlpha: Bool = false
    ) async throws {
        var videoCodec: AVVideoCodecType
        switch format {
		case .h264MP4, .compactMP4, .h264QuickTime: videoCodec = .h264
        case .proRes422: videoCodec = .proRes422
        case .hevcMP4, .hevcMovie: videoCodec = .hevc
        case .proRes422LT: videoCodec = .proRes422LT
        case .proRes422HQ: videoCodec = .proRes422HQ
		case .proRes4444: videoCodec = .proRes4444
        default: throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }

        if preserveAlpha { videoCodec = .proRes4444 }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        let sourcePolicy = try await VideoColorPolicy.resolve(asset: asset, preserveHDR: AppPreferences.preserveHDR())
        let colorPolicy: VideoColorPolicy = videoComposition.map {
            $0.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG ? .hlg : .sdr
        } ?? sourcePolicy
		let base: AVVideoComposition
		if let videoComposition { base = videoComposition }
		else { base = try await VideoColorPolicy.composition(for: asset, policy: colorPolicy) }
		let effectiveComposition = try video.composition(base, format: format, policy: colorPolicy)
        let assetDuration = try await asset.load(.duration)
        let exportRange = timeRange ?? CMTimeRange(start: .zero, duration: assetDuration)
        try await ProjectExporter.validateVideoExport(asset: asset, composition: effectiveComposition, range: exportRange)
        let audioTracks = try await AudioProcessingFormat.exportTracks(in: asset)
		let renderSize = video.size(effectiveComposition.renderSize)
		let outputRate = 1 / effectiveComposition.frameDuration.seconds
		if video != .automatic && !VideoExportCapabilities.supports(format, size: renderSize, fps: outputRate) {
			throw ExportFailure.videoConfiguration
		}
		let targetRate = video.target(format, size: renderSize, rate: outputRate)
		ExportReport.current?.event("Output fps=\(outputRate) video bps=\(targetRate ?? 0) transparency=\(format == .proRes4444 && video.transparency)")
		ExportReport.current?.event("AVAssetWriter video=\(videoCodec.rawValue) dimensions=\(renderSize) audio tracks=\(audioTracks.count)")

        let fileManager = FileManager.default
        let replacementDirectory = try fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: outputURL,
            create: true
        )
        defer { try? fileManager.removeItem(at: replacementDirectory) }
        let temporaryURL = replacementDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.fileExtension)

		let pixelFormat = videoCodec == .h264 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_64RGBAHalf
		let makeVideoReader: AssetSamplePump.Restart = { start in
			let reader = try AVAssetReader(asset: asset)
			reader.timeRange = CMTimeRange(start: start, end: exportRange.end)
			let output = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks,
				videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
			output.alwaysCopiesSampleData = false
			output.videoComposition = effectiveComposition
			guard reader.canAdd(output) else {
				throw ProjectExporter.ExportError.incompatibleFormat(format.title)
			}
			reader.add(output)
			return (reader, output)
		}
		let (reader, videoOutput) = try makeVideoReader(exportRange.start)

		let sourceAudio = try await AudioProcessingFormat.inspect(tracks: audioTracks, stereoMix: audioMix != nil)
		let usesAAC = videoCodec == .hevc || videoCodec == .h264
		let custom = settings.applicable(to: format)
		let audioFormat = try custom == .automatic || audioTracks.isEmpty
			? (usesAAC && !audioTracks.isEmpty ? sourceAudio.forAAC() : sourceAudio)
			: custom.resolve(sourceAudio, format: format)
		let readerFormat = AudioProcessingFormat(sampleRate: audioFormat.sampleRate, channels: sourceAudio.channels)
		let conversion = AudioExportConverter(inputChannels: sourceAudio.channels, output: audioFormat)
		let coverage = try await ExportOutputValidator.AudioCoverage(tracks: audioTracks, range: exportRange, rate: audioFormat.sampleRate)
		let audioSettings: [String: Any] = usesAAC
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: audioFormat.sampleRate,
				AVNumberOfChannelsKey: audioFormat.channels, AVEncoderBitRateKey: custom == .automatic ? (format == .compactMP4 ? min(audioFormat.aacBitRate, 160_000) : audioFormat.aacBitRate) : custom.kbps * 1000]
            : audioFormat.pcmSettings(bitDepth: 24)
		// Audio can run several seconds ahead of the picture. Separate readers
		// keep the picture decoder independent of audio writer backpressure.
		let audioReader: AVAssetReader?
		let audioOutput: AVAssetReaderAudioMixOutput?
		if audioTracks.isEmpty {
			audioReader = nil
            audioOutput = nil
        } else {
			let sound = try AVAssetReader(asset: asset)
			sound.timeRange = exportRange
			audioReader = sound
			let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: readerFormat.floatPCMSettings)
            output.alwaysCopiesSampleData = false
            output.audioMix = audioMix
			guard sound.canAdd(output) else {
                throw ProjectExporter.ExportError.incompatibleFormat(format.title)
            }
			sound.add(output)
            audioOutput = output
        }

        let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: format.fileType ?? .mov)
        writer.shouldOptimizeForNetworkUse = format.supportsFastStart
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: videoCodec,
            AVVideoColorPropertiesKey: colorPolicy.properties,
            AVVideoWidthKey: max(Int(renderSize.width.rounded()), 1),
            AVVideoHeightKey: max(Int(renderSize.height.rounded()), 1),
        ]
		if video.resolution != 0 { videoSettings[AVVideoScalingModeKey] = AVVideoScalingModeResize }
		if videoCodec == .hevc {
            let frameRate = 1 / effectiveComposition.frameDuration.seconds
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
				AVVideoAverageBitRateKey: targetRate ?? 1_000_000,
                AVVideoExpectedSourceFrameRateKey: frameRate,
                kVTCompressionPropertyKey_HDRMetadataInsertionMode as String: kVTHDRMetadataInsertionMode_Auto,
                kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String: false,
            ] as [String: Any]
        }
        if videoCodec == .h264 {
            let frameRate = 1 / effectiveComposition.frameDuration.seconds
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
				AVVideoAverageBitRateKey: targetRate ?? 1_000_000,
                AVVideoExpectedSourceFrameRateKey: frameRate,
            ] as [String: Any]
        }
		guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else { throw ExportFailure.videoConfiguration }
		let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
		if projectTiming || video.fps > 0 { videoInput.mediaTimeScale = 600000 }
		guard writer.canAdd(videoInput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        writer.add(videoInput)

        let audioInput: AVAssetWriterInput?
        if audioOutput != nil {
			guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else { throw ExportFailure.cannotEncode }
			let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            guard writer.canAdd(input) else {
                throw ProjectExporter.ExportError.incompatibleFormat(format.title)
            }
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }

		let readerStop = ExportReaderStop(reader)
		let audioStop = audioReader.map(ExportReaderStop.init)
		defer {
			audioStop?.request()
			readerStop.request()
            if writer.status == .writing { writer.cancelWriting() }
        }
		ExportReport.current?.stage("Starting AVAssetWriter")
        guard writer.startWriting(), reader.startReading() else {
            let underlying = writer.error ?? reader.error
			throw underlying ?? ExportFailure.cannotEncode
        }
		if let audioReader, !audioReader.startReading() {
			throw audioReader.error ?? ExportFailure.unreadable
		}
		let sessionStart = exportRange.start
		writer.startSession(atSourceTime: sessionStart)
		let duration = exportRange.duration.seconds
		let readiness = WriterReadiness()
		ExportReport.current?.stage("Delivering movie samples")
		// A project has a timeline frame clock even when the user leaves
		// export fps on Automatic. Standalone clips can have variable timing.
		let ends = projectTiming || videoCodec == .h264 ? try await ExportOutputValidator.Ends.expected(in: asset, range: exportRange) : nil
		let coversRange = (ends?.video ?? duration) >= duration - 0.001
		let videoPump = AssetSamplePump(reader: reader, writer: writer, input: videoInput,
			samples: ExportSampleReader(reader: reader, output: videoOutput),
			start: sessionStart, duration: duration, progress: progress, readerStop: readerStop, readiness: readiness,
			frameDuration: effectiveComposition.frameDuration, fixedCadence: (projectTiming && coversRange) || video.fps > 0,
			restart: video.fps == 0 && [.compactMP4, .h264MP4].contains(format) ? makeVideoReader : nil)
		var audioDelivery: (@Sendable () async throws -> Void)?
		if let audioInput, let audioOutput, let audioReader, let audioStop {
			let audioPump = AssetSamplePump(reader: audioReader, writer: writer, input: audioInput,
				samples: ExportSampleReader(reader: audioReader, output: audioOutput),
				start: sessionStart, duration: duration, readerStop: audioStop, readiness: readiness, movieEnd: exportRange.end, audioCoverage: coverage, conversion: conversion)
			audioDelivery = { try await audioPump.run() }
		}
		try await AssetSamplePump.deliver({ try await videoPump.run() }, audio: audioDelivery, readiness: readiness)
        try Task.checkCancellation()
		if reader.status == .failed || audioReader?.status == .failed {
			throw reader.error ?? audioReader?.error ?? ExportFailure.unreadable
		}
		ExportReport.current?.stage("Finishing AVAssetWriter")
		try await WriterFinalization(writer).finish(at: exportRange.end)
        guard writer.status == .completed else {
			throw writer.error ?? ExportFailure.cannotEncode
        }
        await progress(0.99)
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
		try await ExportOutputValidator.validate(temporaryURL, duration: duration, video: true, audio: audioOutput != nil, ends: ends, configuration: custom == .automatic ? nil : audioFormat, format: format,
			videoSettings: video, expectedSize: renderSize, projectFrameDuration: projectTiming ? effectiveComposition.frameDuration.seconds : nil)
		ExportReport.current?.stage("Saving output")
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        await progress(1)
    }
}

nonisolated enum AudioOnlyExporter {
    @concurrent
    static func export(
        asset: AVAsset,
        audioMix: AVAudioMix?,
        timeRange: CMTimeRange?,
        format: ExportFormat,
        to outputURL: URL,
		settings: AudioExportSettings = .automatic,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        if let source = asset as? AVURLAsset {
            try ExportFileCommit.protectSources([source.url], destination: outputURL)
        }
        guard format.isAudioOnly else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        if format == .flac {
            try await exportFLAC(
				settings: settings.applicable(to: format), asset: asset,
                audioMix: audioMix,
                timeRange: timeRange,
                to: outputURL,
                progress: progress
            )
            return
        }
        let tracks = try await AudioProcessingFormat.exportTracks(in: asset)
        guard !tracks.isEmpty else { throw ProjectExporter.ExportError.noAudio }

        let fileManager = FileManager.default
        let replacementDirectory = try fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: outputURL,
            create: true
        )
        defer { try? fileManager.removeItem(at: replacementDirectory) }
        let temporaryURL = replacementDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.fileExtension)

        let reader = try AVAssetReader(asset: asset)
        if let timeRange { reader.timeRange = timeRange }
        let sourceFormat = try await AudioProcessingFormat.inspect(tracks: tracks, stereoMix: audioMix != nil)
		let custom = settings.applicable(to: format)
		let audioFormat = try custom == .automatic
			? (format == .m4a ? sourceFormat.forAAC() : sourceFormat)
			: custom.resolve(sourceFormat, format: format)
		let readerFormat = AudioProcessingFormat(sampleRate: audioFormat.sampleRate, channels: sourceFormat.channels)
		let conversion = AudioExportConverter(inputChannels: sourceFormat.channels, output: audioFormat)
        let pcmSettings = audioFormat.pcmSettings(bitDepth: format == .wav ? 16 : 24)
		let readerOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: readerFormat.floatPCMSettings)
        readerOutput.alwaysCopiesSampleData = false
        readerOutput.audioMix = audioMix
        guard reader.canAdd(readerOutput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        reader.add(readerOutput)

        let writerFileType: AVFileType
        let writerSettings: [String: Any]
        switch format {
        case .wav:
            writerFileType = .wav
            writerSettings = pcmSettings
        case .wav24:
            writerFileType = .wav
            writerSettings = pcmSettings
        case .m4a:
			// Use the MPEG-4 edit list for explicit settings so readers
			// can remove priming and trailing padding from the audio timeline.
			writerFileType = custom == .automatic ? .m4a : .mp4
			let bits = custom == .automatic ? audioFormat.aacBitRate : custom.kbps * 1000
			ExportReport.current?.event("AAC rate=\(audioFormat.sampleRate) channels=\(audioFormat.channels) bitsPerSecond=\(bits)")
			writerSettings = [
				AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioFormat.sampleRate,
                AVNumberOfChannelsKey: audioFormat.channels,
				AVEncoderBitRateKey: bits,
            ]
        case .m4aAppleLossless:
			writerFileType = custom == .automatic ? .m4a : .mp4
            writerSettings = [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: audioFormat.sampleRate,
                AVNumberOfChannelsKey: audioFormat.channels,
                AVEncoderBitDepthHintKey: 24,
            ]
        case .flac:
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        default:
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }

        let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: writerFileType)
		guard writer.canApply(outputSettings: writerSettings, forMediaType: .audio) else { throw ExportFailure.cannotEncode }
		let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerSettings)
        guard writer.canAdd(writerInput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        writer.add(writerInput)

		let readerStop = ExportReaderStop(reader)
        defer {
			readerStop.request()
            if writer.status == .writing { writer.cancelWriting() }
        }
		ExportReport.current?.stage("Starting AVAssetWriter")
        guard writer.startWriting(), reader.startReading() else {
            let underlyingError = writer.error ?? reader.error
			throw underlyingError ?? ExportFailure.cannotEncode
        }
        writer.startSession(atSourceTime: timeRange?.start ?? .zero)

        let exportDuration: CMTime
        if let timeRange {
            exportDuration = timeRange.duration
        } else {
            exportDuration = try await asset.load(.duration)
        }
        let duration = max(CMTimeGetSeconds(exportDuration), 0.001)
		let readiness = WriterReadiness()
		let coverage = try await ExportOutputValidator.AudioCoverage(tracks: tracks,
			range: timeRange ?? CMTimeRange(start: .zero, duration: exportDuration), rate: audioFormat.sampleRate)
        let pump = AssetSamplePump(reader: reader, writer: writer, input: writerInput,
			samples: ExportSampleReader(reader: reader, output: readerOutput),
			start: timeRange?.start ?? .zero, duration: duration, progress: progress, readerStop: readerStop, readiness: readiness, audioCoverage: coverage, conversion: conversion)
		ExportReport.current?.stage("Delivering audio samples")
		try await AssetSamplePump.deliver({ try await pump.run() }, audio: nil, readiness: readiness)
		if custom != .automatic && writerFileType == .mp4 {
			writer.endSession(atSourceTime: (timeRange?.start ?? .zero) + exportDuration)
		}
        try Task.checkCancellation()
		ExportReport.current?.stage("Finishing AVAssetWriter")
		try await WriterFinalization(writer).finish()
        guard writer.status == .completed else {
			throw writer.error ?? ExportFailure.cannotEncode
        }
        await progress(0.99)
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
		try await ExportOutputValidator.validate(temporaryURL, duration: duration, video: false, audio: true, configuration: custom == .automatic ? nil : audioFormat, format: format)
		ExportReport.current?.stage("Saving output")
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        await progress(1)
    }

    private static func exportFLAC(
		settings: AudioExportSettings, asset: AVAsset,
        audioMix: AVAudioMix?,
        timeRange: CMTimeRange?,
        to outputURL: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        let temporaryWAV = FileManager.default.temporaryDirectory
            .appendingPathComponent("Trimato-FLAC-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: temporaryWAV) }

        try await export(
            asset: asset,
            audioMix: audioMix,
            timeRange: timeRange,
            format: .wav24,
			to: temporaryWAV, settings: settings,
            progress: { progress($0 * 0.7) }
        )
        let renderedAsset = AVURLAsset(url: temporaryWAV)
        let renderedDuration = try await renderedAsset.load(.duration)
		ExportReport.current?.stage("Converting FLAC with FFmpeg")
        try await FFmpegClipExporter.export(
            sourceURL: temporaryWAV,
            sourceRanges: [CMTimeRange(start: .zero, duration: renderedDuration)],
            hasAudio: true,
            format: .flac,
            to: outputURL,
			settings: settings,
			progress: { progress(0.7 + ($0 * 0.3)) }
        )
    }
}
