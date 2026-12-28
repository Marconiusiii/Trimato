import AVFoundation
import UniformTypeIdentifiers

nonisolated enum ClipExportError: LocalizedError, Equatable {
    case unavailable
    case unsupportedFileType

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Choose a different format instead of Same as original, then export the clip again."
        case .unsupportedFileType:
            return "This clip can't be saved in the selected format. Choose a different format in the Export window."
        }
    }
}

struct ClipExporter {
    static func canPassthrough(asset: AVAsset, sourceContentType: UTType) -> Bool {
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else { return false }
        return (try? passthroughFileType(
            for: sourceContentType,
            supportedFileTypes: session.supportedFileTypes
        )) != nil
    }

    static func export(
        asset: AVAsset,
        timeRange: CMTimeRange,
        sourceContentType: UTType,
        to outputURL: URL
    ) async throws {
        try await export(
            asset: asset,
            sourceRanges: [timeRange],
            sourceContentType: sourceContentType,
            to: outputURL
        )
    }

    static func export(
        asset: AVAsset,
        sourceRanges: [CMTimeRange],
        sourceContentType: UTType,
        to outputURL: URL
    ) async throws {
        if let source = asset as? AVURLAsset {
            try ExportFileCommit.protectSources([source.url], destination: outputURL)
        }
        guard !sourceRanges.isEmpty else { throw ClipExportError.unavailable }
        if let spatial = try await SpatialAudioPlan.clip(asset: asset, ranges: sourceRanges) {
            try await spatial.export(includeSourceVideo: true, to: outputURL, progress: { _ in })
            return
        }
        let exportAsset: AVAsset
        if sourceRanges.count == 1, let range = sourceRanges.first {
            exportAsset = asset
            return try await exportSingleRange(
                asset: exportAsset,
                timeRange: range,
                sourceContentType: sourceContentType,
                to: outputURL
            )
        } else {
            exportAsset = try await EditedCompositionBuilder.build(
                asset: asset,
                sourceRanges: sourceRanges
            )
        }
        let composedDuration = sourceRanges.reduce(.zero) { CMTimeAdd($0, $1.duration) }
        try await exportSingleRange(
            asset: exportAsset,
            timeRange: CMTimeRange(start: .zero, duration: composedDuration),
            sourceContentType: sourceContentType,
            to: outputURL
        )
    }

    static func export(
        asset: AVAsset,
        sourceRanges: [CMTimeRange],
        sourceContentType: UTType?,
        format: ExportFormat,
        to outputURL: URL,
        preserveSpatialAudio: Bool = true,
		settings: AudioExportSettings = .automatic,
		video: VideoExportSettings = .automatic,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        if let source = asset as? AVURLAsset {
            try ExportFileCommit.protectSources([source.url], destination: outputURL)
        }
        guard !sourceRanges.isEmpty else { throw ClipExportError.unavailable }
        if preserveSpatialAudio, let spatial = try await SpatialAudioPlan.clip(asset: asset, ranges: sourceRanges) {
            try spatial.validate(format: format)
            if format == .original {
                try await spatial.export(includeSourceVideo: true, to: outputURL, progress: progress)
            } else {
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try await export(asset: asset, sourceRanges: sourceRanges, sourceContentType: sourceContentType,
					format: format, to: temporary, preserveSpatialAudio: false, video: video, progress: { progress($0 * 0.9) })
                try await spatial.export(video: AVURLAsset(url: temporary), to: outputURL, progress: { progress(0.9 + $0 * 0.1) })
            }
            return
        }
        if format == .original {
            if !preserveSpatialAudio, try await SpatialAudioPlan.detect(in: asset) {
                throw SpatialAudioError.unsupported("Choose a converted format for High-quality Stereo.")
            }
            guard let sourceContentType else { throw ClipExportError.unsupportedFileType }
            try await export(
                asset: asset,
                sourceRanges: sourceRanges,
                sourceContentType: sourceContentType,
                to: outputURL
            )
            progress(1)
            return
        }

        let composition = try await EditedCompositionBuilder.build(
            asset: asset,
            sourceRanges: sourceRanges
        )
        if format.isAudioOnly {
            try await AudioOnlyExporter.export(
                asset: composition,
                audioMix: nil,
                timeRange: nil,
                format: format,
				to: outputURL, settings: settings,
                progress: progress
            )
            return
        }
        // Convert to standard video when the chosen format cannot carry HDR.
        let colorPolicy = try await VideoColorPolicy.resolve(
            asset: composition,
			preserveHDR: (video.preserveHDR ?? AppPreferences.preserveHDR()) && format.supportsHDR
        )
        try colorPolicy.validate(format: format)
        let exportRange = CMTimeRange(start: .zero, duration: sourceRanges.reduce(.zero) { $0 + $1.duration })
        let videoComposition = try await VideoColorPolicy.composition(for: composition, policy: colorPolicy)
		if video != .automatic || settings.applicable(to: format) != .automatic || format.requiresCustomVideoWriter || (colorPolicy == .hlg && [.hevcMP4, .hevcMovie].contains(format)) {
            try await CustomMovieExporter.export(
                asset: composition,
                videoComposition: videoComposition,
                audioMix: nil,
                timeRange: exportRange,
				format: format,
				to: outputURL, settings: settings, video: video,
                progress: progress
            )
            return
        }

        guard let preset = format.exportPreset, let fileType = format.fileType,
              let session = AVAssetExportSession(asset: composition, presetName: preset),
              session.supportedFileTypes.contains(fileType) else {
            throw ProjectExporter.ExportError.incompatibleFormat(format.title)
        }
        try await ProjectExporter.validateVideoExport(asset: composition, composition: videoComposition, range: exportRange)
        session.videoComposition = videoComposition
        session.timeRange = exportRange
        session.shouldOptimizeForNetworkUse = format == .h264MP4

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

        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                progress(min(Double(session.progress), 0.99))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { progressTask.cancel() }
        do {
            try await session.export(to: temporaryURL, as: fileType)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
			try Task.checkCancellation()
			throw error
        }
        try Task.checkCancellation()
        try await ExportOutputValidator.validate(temporaryURL, duration: exportRange.duration.seconds,
            video: true, audio: !(try await composition.loadTracks(withMediaType: .audio)).isEmpty)
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        progressTask.cancel()
        progress(1)
    }

    private static func exportSingleRange(
        asset: AVAsset,
        timeRange: CMTimeRange,
        sourceContentType: UTType,
        to outputURL: URL
    ) async throws {
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw ClipExportError.unavailable
        }

        let requestedType = try passthroughFileType(
            for: sourceContentType,
            supportedFileTypes: session.supportedFileTypes
        )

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
            .appendingPathExtension(outputURL.pathExtension)

        session.timeRange = timeRange
        try await session.export(to: temporaryURL, as: requestedType)

        try await ExportOutputValidator.validate(temporaryURL, duration: timeRange.duration.seconds,
            video: !(try await asset.loadTracks(withMediaType: .video)).isEmpty,
            audio: !(try await asset.loadTracks(withMediaType: .audio)).isEmpty)
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
    }

    static func passthroughFileType(
        for sourceContentType: UTType,
        supportedFileTypes: [AVFileType]
    ) throws -> AVFileType {
        let sourceFileType = AVFileType(rawValue: sourceContentType.identifier)
        guard supportedFileTypes.contains(sourceFileType) else {
            throw ClipExportError.unsupportedFileType
        }
        return sourceFileType
    }
}

extension ClipExporter {
	// Use the same SDR/HDR render paths as a captioned project. For an
	// FFmpeg-only input the project renderer decodes the original at full size.
	@MainActor
	static func burnCaptions(_ cues: [CaptionCue], source: URL, ranges: [CMTimeRange],
		selection: ExportSaveSelection, progress: @escaping ExportProgressHandler) async throws {
		guard !cues.isEmpty, !ranges.isEmpty, !selection.format.isAudioOnly, selection.format != .original else {
			throw ExportProblem("Choose a converted video format and a section containing captions.")
		}
		let info = try await ProjectImportCoordinator.metadata(for: source)
		guard info.hasVideo, let width = info.width, let height = info.height else { throw ExportFailure.missingPicture }
		let record = MediaAssetRecord(name: source.lastPathComponent, originalPath: source.path,
			duration: ProjectTime(seconds: info.duration), naturalWidth: width, naturalHeight: height,
			frameRate: info.frameRate, hasAudio: info.hasAudio, sourceEdit: [], playbackMode: info.playbackMode)
		var movie = try StandaloneClipProjectBuilder.build(asset: record,
			timelineSegments: ranges.map { SourceSegment(sourceRange: ProjectTimeRange($0)) })
		let rate = info.frameRate ?? 0
		movie.format = ProjectFormat(mode: .custom, width: width, height: height, frameRate: rate > 0 ? rate : 30)
		try movie.addCaptionCues(cues)
		try await ProjectExporter.export(project: movie, mediaURLs: [record.id: source], format: selection.format,
			to: selection.url, audioMode: selection.audioMode, settings: selection.settings,
			video: selection.video, progress: progress)
	}
}
