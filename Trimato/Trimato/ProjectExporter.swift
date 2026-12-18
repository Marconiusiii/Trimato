import AVFoundation
import VideoToolbox
import Foundation

enum ProjectExporter {
    enum ExportError: LocalizedError {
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

    enum ExportRangeError: LocalizedError, Equatable {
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
            throw ExportError.encodingFailed(failureDetail(for: NSError(
                domain: AVFoundationErrorDomain, code: AVError.Code.invalidVideoComposition.rawValue)))
        }
    }

    static func export(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        timeRange: ProjectTimeRange? = nil,
        format: ExportFormat = .h264MP4,
        to outputURL: URL,
        audioMode: ExportAudioMode = .preserveSpatial,
        progress: @escaping @MainActor @Sendable (Double) -> Void,
        preserveHDR: Bool = AppPreferences.preserveHDR(),
        webOptimized: Bool = false
    ) async throws {
        try ExportFileCommit.protectSources(Array(mediaURLs.values), destination: outputURL)
		ExportReport.current?.stage("Building project composition")
        let result = try await ProjectCompositionBuilder.build(
            project: project,
            mediaURLs: mediaURLs,
            purpose: .finalExport,
			progress: { [report = ExportReport.current] value in report?.preparation(value) },
            preserveHDR: preserveHDR && format != .compactMP4,
            audioMode: audioMode
        )
        defer {
            for url in result.temporaryMediaURLs { ProxyMediaManager.removeProxy(at: url) }
        }
        let validatedRange = try validatedTimeRange(timeRange, projectDuration: project.duration)
        let fullRange = CMTimeRange(start: .zero, duration: project.duration.cmTime)
        let exportRange = validatedRange?.cmTimeRange ?? fullRange

		ExportReport.current?.event("Preserve HDR=\(preserveHDR) spatial audio=\(result.spatialAudio != nil)")
        if let spatial = result.spatialAudio {
            try spatial.validate(format: format)
            // Render only picture. The original encoded audio is attached afterwards.
            for track in result.composition.tracks(withMediaType: .audio) { result.composition.removeTrack(track) }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            defer { try? FileManager.default.removeItem(at: temporary) }
            let policy: VideoColorPolicy = result.videoComposition?.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG ? .hlg : .sdr
            try policy.validate(format: format)
            if format == .h264QuickTime {
                guard let session = AVAssetExportSession(asset: result.composition, presetName: AVAssetExportPresetHighestQuality) else {
                    throw ExportError.incompatibleFormat(format.title)
                }
                guard let video = result.videoComposition else { throw ExportError.incompatibleFormat(format.title) }
                try await validateVideoExport(asset: result.composition, composition: video, range: fullRange)
                session.videoComposition = video
                session.timeRange = fullRange
				ExportReport.current?.stage("Rendering picture with AVAssetExportSession")
				let observation = ExportReport.current?.observe(session)
				defer { observation?.cancel() }
                try await session.export(to: temporary, as: .mov)
            } else {
                try await CustomMovieExporter.export(asset: result.composition, videoComposition: result.videoComposition,
                    audioMix: nil, timeRange: fullRange, format: format, to: temporary, progress: { progress($0 * 0.9) })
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
                to: outputURL,
                progress: progress
            )
            return
        }

        guard project.hasTimelineVideo, result.videoComposition != nil else {
            throw ExportError.incompatibleFormat(format.title)
        }

        if (webOptimized && format == .h264MP4) || format.requiresCustomVideoWriter || (colorPolicy == .hlg && [.hevcMP4, .hevcMovie].contains(format)) {
            try await CustomMovieExporter.export(
                asset: result.composition,
                videoComposition: result.videoComposition,
                audioMix: result.audioMix,
                timeRange: exportRange,
                format: format,
                to: outputURL,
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
        session.shouldOptimizeForNetworkUse = format == .h264MP4
        session.timeRange = exportRange

        let temporaryDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: outputURL,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let temporaryURL = temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.fileExtension)

        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                progress(min(Double(session.progress), 0.99))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { progressTask.cancel() }
        do {
			ExportReport.current?.stage("Encoding with AVAssetExportSession")
			let observation = ExportReport.current?.observe(session)
			defer { observation?.cancel() }
            try await session.export(to: temporaryURL, as: fileType)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
			try Task.checkCancellation()
			ExportReport.current?.failure(error)
            throw ExportError.encodingFailed(Self.failureDetail(for: error))
        }
		progressTask.cancel()
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
        try await ExportOutputValidator.validate(temporaryURL, duration: exportRange.duration.seconds,
            video: true, audio: !result.composition.tracks(withMediaType: .audio).isEmpty)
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

    nonisolated static func failureDetail(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain,
           nsError.code == AVError.Code.invalidVideoComposition.rawValue {
            return "The video timeline could not be prepared for export. Your project and original media have not been changed.\n\nTechnical details: AVFoundationErrorDomain -11841 (invalid video composition)."
        }
        if let reason = nsError.localizedFailureReason, isUsefulFailureDetail(reason) {
            return reason
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if let reason = underlying.localizedFailureReason, isUsefulFailureDetail(reason) {
                return reason
            }
            if isUsefulFailureDetail(underlying.localizedDescription) {
                return underlying.localizedDescription
            }
        }
        if isUsefulFailureDetail(nsError.localizedDescription) {
            return nsError.localizedDescription
        }
        return "The media encoder stopped before it could finish the file."
    }

    nonisolated static func userFacingMessage(for error: Error) -> String {
        if error is ExportError || error is ClipExportError {
            return error.localizedDescription
        }
        let detail: String
        if error is FFmpegCommandError {
            detail = "The media encoder stopped before it could finish the file."
        } else {
            detail = failureDetail(for: error)
        }
        return ExportError.encodingFailed(detail).localizedDescription
    }

    private nonisolated static func isUsefulFailureDetail(_ detail: String) -> Bool {
        let normalized = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return !normalized.contains("operation couldn’t be completed")
            && !normalized.contains("operation couldn't be completed")
            && !normalized.contains("operation could not be completed")
            && !normalized.contains("unknown error occurred")
            && !normalized.contains("osstatus error")
            && !normalized.contains("error code")
            && !normalized.contains("code=")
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

nonisolated enum CustomMovieExporter {
    @concurrent
    static func export(
        asset: AVAsset,
        videoComposition: AVVideoComposition?,
        audioMix: AVAudioMix?,
        timeRange: CMTimeRange?,
        format: ExportFormat,
        to outputURL: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void,
        preserveAlpha: Bool = false
    ) async throws {
        var videoCodec: AVVideoCodecType
        switch format {
        case .h264MP4, .compactMP4: videoCodec = .h264
        case .proRes422: videoCodec = .proRes422
        case .hevcMP4, .hevcMovie: videoCodec = .hevc
        case .proRes422LT: videoCodec = .proRes422LT
        case .proRes422HQ: videoCodec = .proRes422HQ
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
        let effectiveComposition: AVVideoComposition
        if let videoComposition { effectiveComposition = videoComposition }
        else { effectiveComposition = try await VideoColorPolicy.composition(for: asset, policy: colorPolicy) }
        let assetDuration = try await asset.load(.duration)
        let exportRange = timeRange ?? CMTimeRange(start: .zero, duration: assetDuration)
        try await ProjectExporter.validateVideoExport(asset: asset, composition: effectiveComposition, range: exportRange)
        let audioTracks = try await AudioProcessingFormat.exportTracks(in: asset)
        let renderSize = effectiveComposition.renderSize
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

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = exportRange
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: videoCodec == .h264 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_64RGBAHalf,
            ]
        )
        videoOutput.alwaysCopiesSampleData = false
        videoOutput.videoComposition = effectiveComposition
        guard reader.canAdd(videoOutput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        reader.add(videoOutput)

        let audioFormat = try await AudioProcessingFormat.inspect(tracks: audioTracks, stereoMix: audioMix != nil)
        let audioSettings: [String: Any] = (videoCodec == .hevc || videoCodec == .h264)
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: audioFormat.sampleRate,
               AVNumberOfChannelsKey: audioFormat.channels, AVEncoderBitRateKey: format == .compactMP4 ? min(audioFormat.aacBitRate, 160_000) : audioFormat.aacBitRate]
            : audioFormat.pcmSettings(bitDepth: 24)
        let audioOutput: AVAssetReaderAudioMixOutput?
        if audioTracks.isEmpty {
            audioOutput = nil
        } else {
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: audioFormat.floatPCMSettings)
            output.alwaysCopiesSampleData = false
            output.audioMix = audioMix
            guard reader.canAdd(output) else {
                throw ProjectExporter.ExportError.incompatibleFormat(format.title)
            }
            reader.add(output)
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
        if videoCodec == .hevc {
            let frameRate = 1 / effectiveComposition.frameDuration.seconds
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
                AVVideoAverageBitRateKey: max(Int(renderSize.width * renderSize.height * frameRate * 0.2), 1_000_000),
                AVVideoExpectedSourceFrameRateKey: frameRate,
                kVTCompressionPropertyKey_HDRMetadataInsertionMode as String: kVTHDRMetadataInsertionMode_Auto,
                kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String: false,
            ] as [String: Any]
        }
        if videoCodec == .h264 {
            let frameRate = 1 / effectiveComposition.frameDuration.seconds
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAverageBitRateKey: format == .compactMP4
                    ? ExportFormat.compactVideoBitRate(width: renderSize.width, height: renderSize.height, frameRate: frameRate)
                    : max(Int(renderSize.width * renderSize.height * frameRate * 0.2), 1_000_000),
                AVVideoExpectedSourceFrameRateKey: frameRate,
            ] as [String: Any]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        guard writer.canAdd(videoInput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        writer.add(videoInput)

        let audioInput: AVAssetWriterInput?
        if audioOutput != nil {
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
        defer {
			readerStop.drain()
            if writer.status == .writing { writer.cancelWriting() }
        }
		ExportReport.current?.stage("Starting AVAssetWriter")
        guard writer.startWriting(), reader.startReading() else {
            let underlying = writer.error ?? reader.error
			if let underlying { ExportReport.current?.failure(underlying) }
            throw ProjectExporter.ExportError.encodingFailed(
                underlying.map(ProjectExporter.failureDetail(for:))
                    ?? "The movie encoder could not start."
            )
        }
        let sessionStart = timeRange?.start ?? .zero
        writer.startSession(atSourceTime: sessionStart)
        let exportDuration: CMTime
        if let timeRange {
            exportDuration = timeRange.duration
        } else {
            exportDuration = try await asset.load(.duration)
        }
        let duration = max(CMTimeGetSeconds(exportDuration), 0.001)
		let readiness = WriterReadiness()
		ExportReport.current?.stage("Delivering movie samples")
		let videoPump = AssetSamplePump(reader: reader, writer: writer, input: videoInput,
			output: videoOutput, start: sessionStart, duration: duration, progress: progress, readerStop: readerStop, readiness: readiness)
		var audioDelivery: (@Sendable () async throws -> Void)?
		if let audioInput, let audioOutput {
			let audioPump = AssetSamplePump(reader: reader, writer: writer, input: audioInput,
				output: audioOutput, start: sessionStart, duration: duration, readerStop: readerStop, readiness: readiness)
			audioDelivery = { try await audioPump.run() }
		}
		try await AssetSamplePump.deliver({ try await videoPump.run() }, audio: audioDelivery, readiness: readiness)
        try Task.checkCancellation()
        if reader.status == .failed {
            throw ProjectExporter.ExportError.encodingFailed(
                reader.error.map(ProjectExporter.failureDetail(for:))
                    ?? "The project media could not be read."
            )
        }
		ExportReport.current?.stage("Finishing AVAssetWriter")
		try await WriterFinalization(writer).finish()
        guard writer.status == .completed else {
			if let error = writer.error { ExportReport.current?.failure(error) }
            throw ProjectExporter.ExportError.encodingFailed(
                writer.error.map(ProjectExporter.failureDetail(for:))
                    ?? "The movie file could not be completed."
            )
        }
        await progress(0.99)
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
        try await ExportOutputValidator.validate(temporaryURL, duration: duration, video: true, audio: audioOutput != nil)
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
                asset: asset,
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
        let audioFormat = sourceFormat
        let pcmSettings = audioFormat.pcmSettings(bitDepth: format == .wav ? 16 : 24)
        let readerOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: audioFormat.floatPCMSettings)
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
            writerFileType = .m4a
            writerSettings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioFormat.sampleRate,
                AVNumberOfChannelsKey: audioFormat.channels,
                AVEncoderBitRateKey: audioFormat.aacBitRate,
            ]
        case .m4aAppleLossless:
            writerFileType = .m4a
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
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerSettings)
        guard writer.canAdd(writerInput) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        writer.add(writerInput)

		let readerStop = ExportReaderStop(reader)
        defer {
			readerStop.drain()
            if writer.status == .writing { writer.cancelWriting() }
        }
		ExportReport.current?.stage("Starting AVAssetWriter")
        guard writer.startWriting(), reader.startReading() else {
            let underlyingError = writer.error ?? reader.error
			if let underlyingError { ExportReport.current?.failure(underlyingError) }
            throw ProjectExporter.ExportError.encodingFailed(
                underlyingError.map(ProjectExporter.failureDetail(for:))
                    ?? "The audio encoder could not start."
            )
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
        let pump = AssetSamplePump(reader: reader, writer: writer, input: writerInput,
            output: readerOutput, start: timeRange?.start ?? .zero, duration: duration, progress: progress, readerStop: readerStop, readiness: readiness)
		ExportReport.current?.stage("Delivering audio samples")
		try await AssetSamplePump.deliver({ try await pump.run() }, audio: nil, readiness: readiness)
        try Task.checkCancellation()
		ExportReport.current?.stage("Finishing AVAssetWriter")
		try await WriterFinalization(writer).finish()
        guard writer.status == .completed else {
			if let error = writer.error { ExportReport.current?.failure(error) }
            throw ProjectExporter.ExportError.encodingFailed(
                writer.error.map(ProjectExporter.failureDetail(for:))
                    ?? "The audio file could not be completed."
            )
        }
        await progress(0.99)
        try Task.checkCancellation()
		ExportReport.current?.stage("Validating output")
        try await ExportOutputValidator.validate(temporaryURL, duration: duration, video: false, audio: true)
		ExportReport.current?.stage("Saving output")
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        await progress(1)
    }

    private static func exportFLAC(
        asset: AVAsset,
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
            to: temporaryWAV,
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
            progress: { progress(0.7 + ($0 * 0.3)) }
        )
    }
}
