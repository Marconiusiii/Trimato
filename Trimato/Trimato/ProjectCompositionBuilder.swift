import AVFoundation
import Foundation

nonisolated struct ProjectCompositionResult {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition?
    let audioMix: AVMutableAudioMix?
    var temporaryMediaURLs: [URL]
    var mixProcessors: [TrackMixProcessor] = []
    var mixBindings: [CMPersistentTrackID: ProjectMixBinding] = [:]
    var audioNotice: String? = nil
    var spatialAudio: SpatialAudioPlan? = nil
    var spatialPlaybackAsset: AVAsset? = nil
    var spatialVideoComposition: AVMutableVideoComposition? = nil
    var playbackAsset: AVAsset { spatialPlaybackAsset ?? composition }
    var playbackVideoComposition: AVMutableVideoComposition? { spatialPlaybackAsset == nil ? videoComposition : spatialVideoComposition }
}

nonisolated struct ProjectMixBinding {
    let sourceID: UUID
    let isDescription: Bool
    let isTransition: Bool
}

nonisolated enum ProjectCompositionPurpose: Equatable, Sendable {
    case preview
    case finalExport
}

nonisolated enum ProjectCompositionMediaSelection: Equatable, Sendable {
    case original
    case playbackProxy
}

nonisolated enum ProjectCompositionError: LocalizedError {
    case emptyTimeline
    case missingMedia(String)
    case missingVideo(String)
    case cannotCreateTrack
    case unresolvedFormat
    case audioProcessingFailed(clip: String, track: String, detail: String)
    case audioInsertionFailed(clip: String, track: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .emptyTimeline: "Add at least one clip before previewing or exporting."
        case .missingMedia(let name): "The media file for \(name) is offline."
        case .missingVideo(let name): "\(name) does not contain a usable video track."
        case .cannotCreateTrack: "Trimato could not create the project media tracks."
        case .unresolvedFormat: "Add a clip or choose custom project dimensions before previewing."
        case .audioProcessingFailed(let clip, let track, let detail):
            "Trimato could not process \(clip) on the \(track) track for project playback. \(detail)"
        case .audioInsertionFailed(let clip, let track, let detail):
            "Trimato processed \(clip), but could not add its audio to the \(track) track for project playback. \(detail)"
        }
    }

    static func failureDetail(for error: Error) -> String {
        if let commandError = error as? FFmpegCommandError,
           let diagnostic = ProjectTransitionRenderError.diagnosticSummary(for: commandError) {
            return diagnostic
        }
        let nsError = error as NSError
        if let reason = nsError.localizedFailureReason, isUseful(reason) {
            return reason
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if let reason = underlying.localizedFailureReason, isUseful(reason) {
                return reason
            }
            if isUseful(underlying.localizedDescription) {
                return underlying.localizedDescription
            }
        }
        if isUseful(nsError.localizedDescription) {
            return nsError.localizedDescription
        }
        return "The media framework reported \(nsError.domain) error \(nsError.code)."
    }

    private static func isUseful(_ message: String) -> Bool {
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && !normalized.contains("operation could not be completed")
    }
}

nonisolated private enum CachedCompositionTrack {
    case available(AVAssetTrack)
    case unavailable

    var track: AVAssetTrack? {
        switch self {
        case .available(let track): track
        case .unavailable: nil
        }
    }
}

struct ProjectTransitionRenderError: LocalizedError {
    let transitionID: UUID
    let transitionName: String
    let diagnostics: String?

    var errorDescription: String? {
        var message = "Trimato could not prepare the \(transitionName) transition. Remove the transition to restore project playback."
        if let diagnostics, !diagnostics.isEmpty {
            message += " \(diagnostics)"
        }
        return message
    }

    static func diagnosticSummary(for error: Error) -> String? {
        guard let commandError = error as? FFmpegCommandError else { return nil }
        let ignored = ["Conversion failed!", "Unknown error"]
        return commandError.diagnostics
            .split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { line in
                !line.isEmpty && !ignored.contains(line) && !line.hasPrefix("frame=")
            }
    }
}

@MainActor
private final class ProjectCompositionProgressReporter {
	private var jobCount: Int
    private let progress: @MainActor @Sendable (Double) -> Void
    private var completedJobs = 0
    private var lastProgress = 0.0

    init(jobCount: Int, progress: @escaping @MainActor @Sendable (Double) -> Void) {
        self.jobCount = jobCount
        self.progress = progress
        progress(0)
    }

	func includeAdditionalAudioJobs(_ count: Int) {
		jobCount += count
	}

    func beginJob() -> @MainActor @Sendable (Double) -> Void {
        let completedAtStart = completedJobs
        return { [weak self] value in
            guard let self else { return }
            let bounded = min(max(value, 0), 1)
            let aggregate = ((Double(completedAtStart) + bounded) / Double(max(self.jobCount, 1))) * 0.9
            self.report(aggregate)
        }
    }

    func completeJob() {
        completedJobs = min(completedJobs + 1, jobCount)
        report((Double(completedJobs) / Double(max(jobCount, 1))) * 0.9)
    }

    func finishComposition() {
        report(0.9)
    }

    private func report(_ value: Double) {
        let monotonic = min(max(value, lastProgress), 0.9)
        guard monotonic > lastProgress || monotonic == 0 else { return }
        lastProgress = monotonic
        progress(monotonic)
    }
}

nonisolated enum ProjectCompositionBuilder {
    nonisolated static func mediaSelection(
        for record: MediaAssetRecord,
        purpose: ProjectCompositionPurpose
    ) -> ProjectCompositionMediaSelection {
        purpose == .preview && record.playbackMode == .cachedProxy
            ? .playbackProxy
            : .original
    }

    nonisolated static func requiresPlayabilityInspection(
        for record: MediaAssetRecord,
        purpose: ProjectCompositionPurpose
    ) -> Bool {
        if purpose == .finalExport { return true }
        if record.playbackMode == nil { return true }
        return record.playbackMode == .cachedProxy && record.proxyCacheKey == nil
    }

    @concurrent
    static func build(
        project original: TrimatoProject,
        mediaURLs: [UUID: URL],
        purpose: ProjectCompositionPurpose = .preview,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil,
        preserveHDR: Bool = AppPreferences.preserveHDR(),
        audioMode: ExportAudioMode = .preserveSpatial,
		forceSpatialProcessing: Bool = false,
		exportTimeline: TrimatoProject? = nil
    ) async throws -> ProjectCompositionResult {
		let project = projectWithSilentFreezeIntervals(original)
        if project.tracks.flatMap(\.clips).contains(where: { project.asset(id: $0.assetID)?.image != nil }) {
            let (prepared, urls, images) = try await StillImageRenderer.prepare(project: project, urls: mediaURLs)
            do {
                var result = try await build(project: prepared, mediaURLs: urls, purpose: purpose, progress: progress,
					preserveHDR: preserveHDR, audioMode: audioMode, forceSpatialProcessing: forceSpatialProcessing, exportTimeline: exportTimeline)
                result.temporaryMediaURLs += images
                return result
            } catch { images.forEach { try? FileManager.default.removeItem(at: $0) }; throw error }
        }
        return try await MediaJobContext.$priority.withValue(purpose == .preview ? .interactive : .background) {
            if audioMode == .highQualityStereo {
                // Use the same sample-aligned rendered edit for both delivery
                // choices whenever the project supports spatial processing.
				if exportTimeline == nil, (try? await SpatialAudioPlan.project(project, urls: mediaURLs)) != nil {
                    let spatialResult = try await build(project: project, mediaURLs: mediaURLs, purpose: .finalExport,
                        progress: progress, preserveHDR: preserveHDR, audioMode: .preserveSpatial, forceSpatialProcessing: true)
                    do {
                        guard let source = spatialResult.spatialAudio?.source,
                              let audio = try await AudioProcessingFormat.selectedTrack(in: source),
                              let destination = spatialResult.composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                            throw SpatialAudioError.invalidMovie
                        }
                        for track in spatialResult.composition.tracks(withMediaType: .audio) where track.trackID != destination.trackID {
                            spatialResult.composition.removeTrack(track)
                        }
                        // The rendered master ends on an audio sample boundary. A rounded-up
                        // sample must not extend the movie past its video instructions.
                        let available = try await audio.load(.timeRange)
                        let range = CMTimeRange(start: available.start,
                            duration: CMTimeMinimum(available.duration, project.duration.cmTime))
                        try destination.insertTimeRange(range, of: audio, at: .zero)
                        return ProjectCompositionResult(composition: spatialResult.composition,
                            videoComposition: spatialResult.videoComposition, audioMix: nil,
                            temporaryMediaURLs: spatialResult.temporaryMediaURLs)
                    } catch {
                        for url in spatialResult.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) }
                        throw error
                    }
                }
                var urls = mediaURLs
                var temporary: [URL] = []
                do {
                    let ids = Set(project.tracks.filter { $0.kind == .audio }.flatMap(\.clips).map(\.assetID))
                        .union(project.cutaways.filter { $0.audioMode == .sourceAudio }.map(\.assetID))
                    for id in ids {
                        if let url = urls[id], try await SpatialAudioPlan.detect(in: AVURLAsset(url: url)) {
                            let stereo = try await SpatialAudioPlan.stereoSource(url)
                            temporary.append(stereo)
                            urls[id] = stereo
                        }
                    }
					var result = try await buildComposition(project: project, mediaURLs: urls, purpose: purpose, progress: progress, preserveHDR: preserveHDR, exportTimeline: exportTimeline)
                    result.temporaryMediaURLs += temporary
                    return result
                } catch { for url in temporary { try? FileManager.default.removeItem(at: url) }; throw error }
            }
            let plan: SpatialAudioPlan?
            let spatial: SpatialAudioPlan?
            do {
                var candidate = audioMode == .preserveSpatial ? try await SpatialAudioPlan.project(project, urls: mediaURLs) : nil
                if forceSpatialProcessing, let source = candidate?.source.url, candidate?.processing == nil {
                    let regions = try project.tracks.filter { $0.kind == .audio }.flatMap {
                        try SpatialAudioRenderPlan.project(project, source: source, track: $0, urls: mediaURLs).regions
                    }
                    candidate?.processing = SpatialAudioRenderPlan(source: source, duration: project.duration.seconds, regions: regions)
                }
                plan = candidate
                spatial = try await plan?.materialized()
            } catch SpatialAudioError.unsupported(let reason) where purpose == .preview {
                var result = try await build(project: project, mediaURLs: mediaURLs, purpose: purpose, progress: progress, preserveHDR: preserveHDR, audioMode: .highQualityStereo)
                result.audioNotice = "Stereo preview. " + reason
                return result
            }
            var pictureProject = project
            if plan?.processing != nil {
                let audioIDs = Set(project.tracks.filter { $0.kind == .audio }.map(\.id))
                pictureProject.transitions.removeAll { audioIDs.contains($0.trackID) }
                pictureProject.masterVolumeDB = 0
                for index in pictureProject.tracks.indices where pictureProject.tracks[index].kind == .audio {
                    pictureProject.tracks[index].mix = .neutral
                    pictureProject.tracks[index].isMuted = false
                    for clip in pictureProject.tracks[index].clips.indices { pictureProject.tracks[index].clips[clip].audioSettings = .neutral }
                }
            }
            var result: ProjectCompositionResult
            do {
                result = try await buildComposition(project: pictureProject, mediaURLs: mediaURLs, purpose: purpose, progress: progress, preserveHDR: preserveHDR)
            } catch {
                if let url = spatial?.temporaryURL { try? FileManager.default.removeItem(at: url) }
                throw error
            }
            if let url = spatial?.temporaryURL { result.temporaryMediaURLs.append(url) }
            do {
                result.spatialAudio = spatial
                if let spatial, purpose == .preview {
                    let (movie, mapping) = try await spatial.movie(video: result.composition)
                    result.spatialPlaybackAsset = movie
                    let playbackDuration = try await movie.load(.duration)
                    result.spatialVideoComposition = try SpatialAudioPlan.remap(result.videoComposition, tracks: mapping,
                        playbackDuration: playbackDuration)
                    if let video = result.spatialVideoComposition {
                        let range = CMTimeRange(start: .zero, duration: playbackDuration)
                        let valid: Bool
                        if #available(macOS 15, *) {
                            valid = video.isValid(for: try await movie.load(.tracks), assetDuration: playbackDuration,
                                timeRange: range, validationDelegate: nil)
                        } else {
                            valid = try await video.isValid(for: movie, timeRange: range, validationDelegate: nil)
                        }
                        guard valid else { throw SpatialAudioError.videoAssemblyFailed }
                    }
                    result = ProjectCompositionResult(composition: result.composition, videoComposition: result.videoComposition,
                        audioMix: nil, temporaryMediaURLs: result.temporaryMediaURLs, spatialAudio: spatial,
                        spatialPlaybackAsset: movie, spatialVideoComposition: result.spatialVideoComposition)
                }
                return result
            } catch {
                for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
    }

	private static func projectWithSilentFreezeIntervals(_ project: TrimatoProject) -> TrimatoProject {
		let images = Set(project.media.filter { $0.image != nil }.map(\.id))
		let generators = Set(project.media.filter { $0.generator?.kind == .silence }.map(\.id))
		guard !images.isEmpty, !generators.isEmpty else { return project }

		let video = Dictionary(project.tracks.filter { $0.kind == .video }
			.flatMap(\.clips).filter { images.contains($0.assetID) }.map { ($0.id, $0) },
			uniquingKeysWith: { first, _ in first })
		let transitionClips = Set(project.transitions.flatMap { [$0.leadingClipID, $0.trailingClipID].compactMap { $0 } })
		var rendered = project
		for index in rendered.tracks.indices where rendered.tracks[index].kind == .audio {
			let clips = rendered.tracks[index].clips
			guard clips.contains(where: { !generators.contains($0.assetID) && $0.visibleDuration.isPositive }) else { continue }
			// Real media on either side retains its absolute position. AVFoundation
			// renders the interval between those segments as silence.
			rendered.tracks[index].clips.removeAll { clip in
				guard generators.contains(clip.assetID), !transitionClips.contains(clip.id),
				      let partnerID = clip.linkedClipID, let hold = video[partnerID] else { return false }
				return hold.linkedClipID == clip.id && hold.timelineStart == clip.timelineStart && hold.duration == clip.duration
			}
		}
		return rendered
	}

    @concurrent
    private static func buildComposition(
        project: TrimatoProject,
        mediaURLs: [UUID: URL],
        purpose: ProjectCompositionPurpose = .preview,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil,
		preserveHDR: Bool = AppPreferences.preserveHDR(),
		exportTimeline: TrimatoProject? = nil
	) async throws -> ProjectCompositionResult {
		let timeline = exportTimeline ?? project
		guard project.tracks.contains(where: { !$0.clips.isEmpty }) else { throw ProjectCompositionError.emptyTimeline }
        var sourceFormats: [AudioProcessingFormat] = []
        let audioIDs = Set(project.tracks.filter { $0.kind == .audio }.flatMap(\.clips).map(\.assetID))
        for id in audioIDs {
            guard let url = mediaURLs[id] else { continue }
			let asset = AVURLAsset(url: url)
			if let track = try await AudioProcessingFormat.selectedTrack(in: asset) {
				let format = try await AudioProcessingFormat.inspect(tracks: [track], stereoMix: false)
				sourceFormats.append(format)
				if let report = ExportReport.current, sourceFormats.count <= 12 {
					await report.source(asset, track: track, format: format)
				}
                continue
            }
            let report = try await FFmpegMediaProbe.inspect(url: url)
            if let audio = report.audioStream {
                sourceFormats.append(AudioProcessingFormat(sampleRate: Double(audio.sampleRate ?? "") ?? 0,
                                                           channels: audio.channels ?? 0))
            }
        }
        let projectAudioFormat = try AudioProcessingFormat.select(sourceFormats, stereoMix: true)
        let colorPolicy = try await VideoColorPolicy.resolve(project: project, urls: mediaURLs, preserveHDR: preserveHDR)
        let (project, mediaURLs, filteredURLs) = try await ClipFilterRenderer.prepare(project: project, urls: mediaURLs)
        let composition = AVMutableComposition()
        var primaryVideo: AVMutableCompositionTrack?
        var cutawayVideo: AVMutableCompositionTrack?
        var additionalVideoTracks: [(track: AVMutableCompositionTrack, transforms: [(ProjectTimeRange, CGAffineTransform)], source: TimelineTrack?)] = []
        var additionalAudioTracks: [(track: AVMutableCompositionTrack, source: TimelineTrack, isDescription: Bool)] = []
        var transitionVideoTracks: [(track: AVMutableCompositionTrack, range: ProjectTimeRange, sourceID: UUID)] = []
        var transitionAudioTracks: [(track: AVMutableCompositionTrack, source: TimelineTrack, isDescription: Bool)] = []

        let renderSize: CGSize? = {
            guard let width = project.format.width, let height = project.format.height,
                  width > 0, height > 0 else { return nil }
            return CGSize(width: width, height: height)
        }()
        let projectFrameRate = ProjectFormat.stableFrameRate(project.format.frameRate ?? 30)
        let progressReporter = await MainActor.run { progress.map {
            ProjectCompositionProgressReporter(
                jobCount: renderJobCount(project: project, hasRenderSize: renderSize != nil),
                progress: $0
            )
        } }
        var assets: [UUID: AVURLAsset] = [:]
        var videoSourceTracks: [UUID: CachedCompositionTrack] = [:]
        var audioSourceTracks: [UUID: CachedCompositionTrack] = [:]
        var videoTransforms: [UUID: CGAffineTransform] = [:]
        var temporaryMediaURLs: [URL] = filteredURLs
        var shouldPreserveTemporaryMedia = false
        defer {
            if !shouldPreserveTemporaryMedia {
                for url in temporaryMediaURLs {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        var imageBlends: [CMPersistentTrackID: [(CMTimeRange, ImageAppearance.Blend)]] = [:]
        var primaryTransforms: [(ProjectTimeRange, CGAffineTransform)] = []
        var cutawayTransforms: [(ProjectTimeRange, CGAffineTransform)] = []
        for cutaway in project.cutaways {
            let assetRecord = try requireAsset(cutaway.assetID, in: project)
            let asset = try await preparedAsset(
                assetRecord,
                urls: mediaURLs,
                purpose: purpose,
                cache: &assets,
                temporaryMediaURLs: &temporaryMediaURLs
            )
            guard let video = try await sourceTrack(
                for: assetRecord.id,
                mediaType: .video,
                asset: asset,
                cache: &videoSourceTracks
            ) else {
                throw ProjectCompositionError.missingVideo(assetRecord.name)
            }
            guard let renderSize else { throw ProjectCompositionError.unresolvedFormat }
            if cutawayVideo == nil {
                cutawayVideo = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                )
            }
            guard let cutawayVideo else { throw ProjectCompositionError.cannotCreateTrack }
            if let appearance = project.timelineClip(id: cutaway.id)?.imageAppearance, appearance.blend != .normal {
                imageBlends[cutawayVideo.trackID, default: []].append((CMTimeRange(start: cutaway.start.cmTime, duration: cutaway.duration.cmTime), appearance.blend))
            }
            let transform = try await cachedDisplayTransform(
                for: assetRecord.id,
                track: video,
                renderSize: renderSize,
                cache: &videoTransforms
            )
            var cutawayCursor = cutaway.start
            for segment in cutaway.segments {
                let range = segment.sourceRange.cmTimeRange
                try cutawayVideo.insertTimeRange(range, of: video, at: cutawayCursor.cmTime)
                cutawayTransforms.append((
                    ProjectTimeRange(start: cutawayCursor, duration: segment.duration),
                    transform
                ))
                cutawayCursor = cutawayCursor + segment.duration
            }
        }

        // Separate description audio only when a user has moved it onto a mixed track.
        // This keeps its voice outside the show's ducking envelope without adding tracks
        // for ordinary clips.
        let compositionSources = project.tracks.flatMap { track -> [TimelineTrack] in
            guard track.kind == .audio else { return [track] }
            let descriptions = track.clips.filter { project.asset(id: $0.assetID)?.recordingPurpose == .audioDescription }
            guard !descriptions.isEmpty, descriptions.count < track.clips.count else { return [track] }
            var show = track
            show.clips.removeAll { project.asset(id: $0.assetID)?.recordingPurpose == .audioDescription }
            var description = track
            description.clips = descriptions
            return [show, description]
        }
        for timelineTrack in compositionSources {
            if timelineTrack.kind == .video {
                guard let renderSize else { throw ProjectCompositionError.unresolvedFormat }
                guard let compositionTrack = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else { throw ProjectCompositionError.cannotCreateTrack }
                var transforms: [(ProjectTimeRange, CGAffineTransform)] = []
                for clip in timelineTrack.sortedClips {
                    if project.cutaways.contains(where: { $0.id == clip.id }) { continue }
                    guard clip.visibleDuration.isPositive else { continue }
                    let record = try requireAsset(clip.assetID, in: project)
                    let asset = try await preparedAsset(
                        record, urls: mediaURLs, purpose: purpose, cache: &assets,
                        temporaryMediaURLs: &temporaryMediaURLs
                    )
                    guard let source = try await sourceTrack(
                        for: record.id,
                        mediaType: .video,
                        asset: asset,
                        cache: &videoSourceTracks
                    ) else {
                        // Older primary records can describe picture even when the
                        // resolved source contains only audio. Keep that audio usable.
                        if timelineTrack.role == .primaryVideo,
                           try await sourceTrack(
                               for: record.id,
                               mediaType: .audio,
                               asset: asset,
                               cache: &audioSourceTracks
                           ) != nil { continue }
                        throw ProjectCompositionError.missingVideo(record.name)
                    }
                    let transform = try await cachedDisplayTransform(
                        for: record.id,
                        track: source,
                        renderSize: renderSize,
                        cache: &videoTransforms
                    )
                    if let appearance = clip.imageAppearance, appearance.blend != .normal {
                        imageBlends[compositionTrack.trackID, default: []].append((CMTimeRange(start: clip.visibleTimelineStart.cmTime, duration: clip.visibleDuration.cmTime), appearance.blend))
                    }
					let availableVideo = try await source.load(.timeRange)
                    var destination = clip.visibleTimelineStart
                    for segment in clip.visibleSegments {
						let requested = segment.sourceRange.cmTimeRange
						let part = CMTimeRangeGetIntersection(requested, otherRange: availableVideo)
						if part.isValid, part.duration > .zero {
							let start = destination.cmTime + (part.start - requested.start)
							try compositionTrack.insertTimeRange(part, of: source, at: start)
							transforms.append((ProjectTimeRange(CMTimeRange(start: start, duration: part.duration)), transform))
						}
                        destination = destination + segment.duration
                    }
                }
                if transforms.isEmpty {
                    composition.removeTrack(compositionTrack)
                    continue
                }
                if timelineTrack.role == .primaryVideo {
                    primaryVideo = compositionTrack
                    primaryTransforms = transforms
                } else {
                    additionalVideoTracks.append((compositionTrack, transforms, timelineTrack))
                }
            } else {
                guard let compositionTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else { throw ProjectCompositionError.cannotCreateTrack }
				// Inspect the entire logical track before inserting the first edit.
				// A later effect can require conversion of an earlier camera clip.
				var inputs: [(clip: TimelineClip, track: AVAssetTrack?, channels: Int, render: Bool, needsPCMConversion: Bool)] = []
				var layouts = Set<AudioProcessingFormat.PCMLayout>()
				var hasCompressedSource = false
				for clip in timelineTrack.sortedClips where clip.visibleDuration.isPositive {
					try Task.checkCancellation()
					let record = try requireAsset(clip.assetID, in: project)
					let asset = try await preparedAsset(record, urls: mediaURLs, purpose: purpose,
						cache: &assets, temporaryMediaURLs: &temporaryMediaURLs)
					let track = try await sourceTrack(for: record.id, mediaType: .audio, asset: asset, cache: &audioSourceTracks)
					let descriptions = try await track?.load(.formatDescriptions) ?? []
					let format = descriptions.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
					let channels = Int(format?.mChannelsPerFrame ?? 2)
					let render = !clip.audioSettings.isNeutral || channels != 2 || format?.mSampleRate != projectAudioFormat.sampleRate
					let pcm = descriptions.compactMap(AudioProcessingFormat.PCMLayout.init)
					let compressed = descriptions.contains { description in
						guard let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return false }
						return stream.pointee.mFormatID != kAudioFormatLinearPCM
					}
					if render { layouts.insert(.rendered) }
					else {
						layouts.formUnion(pcm)
						if compressed { hasCompressedSource = true }
					}
					inputs.append((clip, track, channels, render, compressed || pcm.contains { $0 != .rendered }))
				}
				// Compressed samples have no PCM layout. A track that switches
				// from camera AAC to processed PCM can silently lose later edits.
				let matchPCM = layouts.count > 1 || (hasCompressedSource && !layouts.isEmpty)
				let extraJobs = inputs.filter { $0.clip.audioSettings.isNeutral && ($0.render || (matchPCM && $0.needsPCMConversion)) }.count
				if extraJobs > 0 { await progressReporter?.includeAdditionalAudioJobs(extraJobs) }
				if matchPCM {
					let converted = inputs.filter { !$0.render && $0.needsPCMConversion }
					if let first = converted.first {
						ExportReport.current?.event("Matching PCM clips=\(converted.count) first timeline seconds=\(first.clip.visibleTimelineStart.seconds)")
					}
				}
				for input in inputs {
					try Task.checkCancellation()
					let clip = input.clip
					let channels = input.channels
					var source = input.track
					var renderedAudioAsset: AVURLAsset?
					var usesRenderedAudio = false
					if input.render || (matchPCM && input.needsPCMConversion) {
						guard let sourceURL = mediaURLs[clip.assetID] else { throw ProjectCompositionError.missingMedia(clip.displayName) }
                        let renderedURL: URL
                        do {
                            renderedURL = try await FFmpegTimelineEffectRenderer.renderAudio(
                                sourceURL: sourceURL,
                                segments: clip.segments,
                                settings: clip.audioSettings,
                                stereo: true,
                                sourceChannels: Int(channels),
                                sampleRate: Int(projectAudioFormat.sampleRate),
                                progress: await progressReporter?.beginJob()
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw ProjectCompositionError.audioProcessingFailed(
                                clip: clip.displayName,
                                track: timelineTrack.name,
                                detail: ProjectCompositionError.failureDetail(for: error)
                            )
                        }
                        await progressReporter?.completeJob()
                        temporaryMediaURLs.append(renderedURL)
                        let retainedAsset = AVURLAsset(url: renderedURL)
                        renderedAudioAsset = retainedAsset
                        source = try await retainedAsset.loadTracks(withMediaType: .audio).first
                        usesRenderedAudio = true
                    }
                    guard let source else { continue }
                    var destination = clip.visibleTimelineStart
                    if usesRenderedAudio {
                        let available = try await source.load(.timeRange)
                        let requested = CMTimeRange(
                            start: CMTimeAdd(available.start, clip.hiddenBeforeTimeline.cmTime),
                            duration: clip.visibleDuration.cmTime
                        )
                        let portion = CMTimeRangeGetIntersection(requested, otherRange: available)
                        if portion.isValid, !portion.isEmpty {
                            do {
                                try compositionTrack.insertTimeRange(portion, of: source, at: destination.cmTime)
                            } catch {
                                throw ProjectCompositionError.audioInsertionFailed(
                                    clip: clip.displayName,
                                    track: timelineTrack.name,
                                    detail: ProjectCompositionError.failureDetail(for: error)
                                )
                            }
                        }
                        withExtendedLifetime(renderedAudioAsset) {}
                        continue
                    }
                    let available = try await source.load(.timeRange)
                    for segment in clip.visibleSegments {
                        let portion = CMTimeRangeGetIntersection(segment.sourceRange.cmTimeRange, otherRange: available)
                        if portion.isValid, !portion.isEmpty {
                            let offset = CMTimeSubtract(portion.start, segment.sourceRange.start.cmTime)
                            do {
                                try compositionTrack.insertTimeRange(
                                    portion,
                                    of: source,
                                    at: CMTimeAdd(destination.cmTime, offset)
                                )
                            } catch {
                                throw ProjectCompositionError.audioInsertionFailed(
                                    clip: clip.displayName,
                                    track: timelineTrack.name,
                                    detail: ProjectCompositionError.failureDetail(for: error)
                                )
                            }
                        }
                        destination = destination + segment.duration
                    }
                }
                additionalAudioTracks.append((compositionTrack, timelineTrack,
                    timelineTrack.clips.allSatisfy { project.asset(id: $0.assetID)?.recordingPurpose == .audioDescription }))
            }
        }

        for transition in project.transitions {
            guard transition.edge == .between,
                  case .audio(let type) = transition.kind,
                  type != .fade,
                  let track = project.track(id: transition.trackID),
                  let leadingID = transition.leadingClipID,
                  let trailingID = transition.trailingClipID,
                  let leading = track.clips.first(where: { $0.id == leadingID }),
                  let trailing = track.clips.first(where: { $0.id == trailingID }),
                  let leadingURL = mediaURLs[leading.assetID],
                  let trailingURL = mediaURLs[trailing.assetID] else { continue }
            let leadingDescription = project.asset(id: leading.assetID)?.recordingPurpose == .audioDescription
            let trailingDescription = project.asset(id: trailing.assetID)?.recordingPurpose == .audioDescription
            let passes = leadingDescription == trailingDescription
                ? [(false, false, leadingDescription)]
                : [(false, true, leadingDescription), (true, false, trailingDescription)]
            for (muteLeading, muteTrailing, isDescription) in passes {
            let renderedURL: URL
            do {
                renderedURL = try await FFmpegTimelineEffectRenderer.renderAudioTransition(
                    leadingURL: leadingURL,
                    trailingURL: trailingURL,
                    leadingClip: leading,
                    trailingClip: trailing,
                    type: type,
                    duration: transition.duration,
                    curve: transition.effectiveAudioCurve,
                    muteLeading: muteLeading, muteTrailing: muteTrailing,
                    sampleRate: Int(projectAudioFormat.sampleRate),
                    leadingIsGenerator: project.asset(id: leading.assetID)?.generator != nil,
                    trailingIsGenerator: project.asset(id: trailing.assetID)?.generator != nil,
                    progress: await progressReporter?.beginJob()
                )
                await progressReporter?.completeJob()
            } catch {
                throw ProjectTransitionRenderError(
                    transitionID: transition.id,
                    transitionName: transition.displayName,
                    diagnostics: ProjectTransitionRenderError.diagnosticSummary(for: error)
                )
            }
            temporaryMediaURLs.append(renderedURL)
            let renderedAsset = AVURLAsset(url: renderedURL)
            guard let source = try await renderedAsset.loadTracks(withMediaType: .audio).first,
                  let transitionTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                  ) else { throw ProjectCompositionError.cannotCreateTrack }
            let sourceRange = try await transitionSourceRange(
                for: source,
                requestedDuration: transition.duration,
                mediaDescription: "audio"
            )
            let start = max(trailing.timelineStart - ProjectTime(seconds: transition.duration.seconds / 2), .zero)
            try transitionTrack.insertTimeRange(sourceRange, of: source, at: start.cmTime)
            transitionAudioTracks.append((
                transitionTrack,
                track, isDescription
            ))
            }
        }

        if let renderSize, let width = project.format.width, let height = project.format.height {
            for transition in project.transitions {
                guard transition.edge == .between,
                      case .video(let type) = transition.kind,
                      type != .fade,
                      let track = project.track(id: transition.trackID),
                      let leadingID = transition.leadingClipID,
                      let trailingID = transition.trailingClipID,
                      let leading = track.clips.first(where: { $0.id == leadingID }),
                      let trailing = track.clips.first(where: { $0.id == trailingID }),
                      let leadingURL = mediaURLs[leading.assetID],
                      let trailingURL = mediaURLs[trailing.assetID] else { continue }
                let renderedURL: URL
                do {
                    renderedURL = try await FFmpegTimelineEffectRenderer.renderVideoTransition(
                        leadingURL: leadingURL,
                        trailingURL: trailingURL,
                        leadingClip: leading,
                        trailingClip: trailing,
                        type: type,
                        ease: transition.effectiveVideoEase,
                        duration: transition.duration,
                        width: width,
                        height: height,
                        frameRate: projectFrameRate,
                        leadingIsGenerator: project.asset(id: leading.assetID)?.generator != nil,
                        trailingIsGenerator: project.asset(id: trailing.assetID)?.generator != nil,
                        progress: await progressReporter?.beginJob()
                    )
                    await progressReporter?.completeJob()
                } catch {
                    throw ProjectTransitionRenderError(
                        transitionID: transition.id,
                        transitionName: transition.displayName,
                        diagnostics: ProjectTransitionRenderError.diagnosticSummary(for: error)
                    )
                }
                temporaryMediaURLs.append(renderedURL)
                let renderedAsset = AVURLAsset(url: renderedURL)
                guard let source = try await renderedAsset.loadTracks(withMediaType: .video).first,
                      let transitionTrack = composition.addMutableTrack(
                        withMediaType: .video,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                      ) else { throw ProjectCompositionError.cannotCreateTrack }
                let renderedFrameRate = Double(try await source.load(.nominalFrameRate))
                guard abs(renderedFrameRate - projectFrameRate) <= 0.001 else {
                    throw ProjectTransitionRenderError(
                        transitionID: transition.id,
                        transitionName: transition.displayName,
                        diagnostics: "The rendered frame rate did not match the project frame rate."
                    )
                }
                let sourceRange = try await transitionSourceRange(
                    for: source,
                    requestedDuration: transition.duration,
                    mediaDescription: "video"
                )
                let start = max(trailing.timelineStart - ProjectTime(seconds: transition.duration.seconds / 2), .zero)
                try transitionTrack.insertTimeRange(sourceRange, of: source, at: start.cmTime)
                transitionVideoTracks.append((transitionTrack,
                    ProjectTimeRange(start: start, duration: transition.duration), track.id))
                _ = renderSize
            }
        }

        if colorPolicy == .hlg, purpose == .finalExport, let renderSize {
            // Composite SDR caption artwork as a separate native video layer. Passing
            // the HDR picture through Core Animation's post-processing surface can clip it.
            for cue in project.captionTrack?.captionCues ?? [] {
                let start = max(cue.start, .zero)
				let end = min(cue.end, timeline.duration)
                guard end > start else { continue }
                var definition = GeneratorDefinition()
                definition.kind = .text
                definition.width = Int(renderSize.width)
                definition.height = Int(renderSize.height)
                definition.frameRate = projectFrameRate
                definition.duration = end - start
                definition.textSettings.apply(.caption)
                definition.textSettings.text = cue.text
                let url = try await GeneratorRenderer.ensure(definition)
                let asset = AVURLAsset(url: url)
                guard let source = try await asset.loadTracks(withMediaType: .video).first,
                      let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw ProjectCompositionError.cannotCreateTrack
                }
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: (end - start).cmTime), of: source, at: start.cmTime)
                additionalVideoTracks.append((track, [(ProjectTimeRange(start: start, duration: end - start), .identity)], nil))
            }
        }

		if exportTimeline != nil, project.hasTimelineVideo, composition.duration < timeline.duration.cmTime {
			composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: timeline.duration.cmTime))
		}
        let videoComposition: AVMutableVideoComposition?
        if primaryVideo != nil || cutawayVideo != nil || !additionalVideoTracks.isEmpty {
            guard let renderSize else { throw ProjectCompositionError.unresolvedFormat }
			let exportAsset = composition
			let composition = AVMutableVideoComposition()
            composition.renderSize = renderSize
            colorPolicy.apply(to: composition)
            composition.frameDuration = CMTime(
                seconds: 1 / projectFrameRate,
                preferredTimescale: ProjectTime.defaultTimescale
            )
			let instructions = makeVideoInstructions(
				duration: timeline.duration,
                primaryTrack: primaryVideo,
                primaryTransforms: primaryTransforms,
                cutawayTrack: cutawayVideo,
                cutawayTransforms: cutawayTransforms,
                cutaways: project.cutaways,
                additionalTracks: additionalVideoTracks,
                transitionTracks: transitionVideoTracks,
                transitions: project.transitions,
                primaryTimelineTrack: project.tracks.first(where: { $0.role == .primaryVideo }),
				timelineTracks: project.tracks, omitEmptyPrimary: exportTimeline != nil
            )
			composition.instructions = instructions
			if exportTimeline != nil {
				try await supplyGapFrames(in: instructions, asset: exportAsset, rate: projectFrameRate)
			}
            if !imageBlends.isEmpty {
                composition.customVideoCompositorClass = ImageBlendCompositor.self
                composition.instructions = composition.instructions.compactMap { ($0 as? AVVideoCompositionInstruction).map { {
                    let instruction = ImageBlendInstruction.wrapping($0, blends: imageBlends)
                    if colorPolicy == .hlg { instruction.outputColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)! }
                    return instruction
                }($0) } }
            }
            if purpose == .finalExport, colorPolicy == .sdr {
                try CaptionOverlayRenderer.apply(
                    cues: project.captionTrack?.captionCues ?? [],
                    to: composition,
                    renderSize: renderSize,
					duration: timeline.duration
                )
            }
            videoComposition = composition
        } else {
            videoComposition = nil
        }

        var mixProcessors: [TrackMixProcessor] = []
        var mixBindings: [CMPersistentTrackID: ProjectMixBinding] = [:]
        var parameters: [AVMutableAudioMixInputParameters] = []
        for (items, isTransition) in [(additionalAudioTracks, false), (transitionAudioTracks, true)] {
            for item in items {
                let input = AVMutableAudioMixInputParameters(track: item.track)
                let processor = TrackMixProcessor(trackID: item.source.id,
                    matrix: item.source.mix.matrix(masterDB: project.masterVolumeDB, silent: item.source.isMuted))
                input.audioTapProcessor = try processor.makeTap()
                mixProcessors.append(processor)
                mixBindings[item.track.trackID] = ProjectMixBinding(sourceID: item.source.id,
                    isDescription: item.isDescription, isTransition: isTransition)
                parameters.append(input)
            }
        }
        let audioMix: AVMutableAudioMix?
        if parameters.isEmpty { audioMix = nil }
        else {
            let base = AVMutableAudioMix()
            base.inputParameters = parameters
			audioMix = refreshingAudioEnvelopes(project: timeline, original: base, bindings: mixBindings)
        }

        let result = ProjectCompositionResult(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: audioMix,
            temporaryMediaURLs: temporaryMediaURLs,
            mixProcessors: mixProcessors,
            mixBindings: mixBindings
        )
        await progressReporter?.finishComposition()
        shouldPreserveTemporaryMedia = true
        return result
    }

    static func refreshingAudioEnvelopes(project: TrimatoProject, original: AVAudioMix,
                                         bindings: [CMPersistentTrackID: ProjectMixBinding]) -> AVMutableAudioMix {
        let mix = AVMutableAudioMix()
        let sourceAudioCutaways = project.cutaways.filter { $0.audioMode == .sourceAudio }
        let duckedRanges = project.descriptionDucking.ranges(in: project)
        mix.inputParameters = original.inputParameters.map { originalInput in
            guard let binding = bindings[originalInput.trackID],
                  let track = project.track(id: binding.sourceID) else { return originalInput }
            let input = AVMutableAudioMixInputParameters()
            input.trackID = originalInput.trackID
            input.audioTapProcessor = originalInput.audioTapProcessor
            applyBaseAudioEnvelope(duration: project.duration,
                transitions: binding.isTransition ? [] : project.transitions.filter { $0.trackID == track.id },
                on: track,
                mutedRanges: !binding.isTransition && track.role == .primaryAudio ? sourceAudioCutaways.map {
                    ProjectTimeRange(start: $0.start, duration: $0.duration)
                } : [],
                parameters: input, ducking: project.descriptionDucking,
                duckedRanges: binding.isDescription ? [] : duckedRanges)
            return input
        }
        return mix
    }

    @concurrent
    private static func transitionSourceRange(
        for track: AVAssetTrack,
        requestedDuration: ProjectTime,
        mediaDescription: String
    ) async throws -> CMTimeRange {
        let available = try await track.load(.timeRange)
        let requested = requestedDuration.cmTime
        guard available.isValid,
              !available.isEmpty,
              CMTimeCompare(available.duration, requested) >= 0 else {
            throw ProjectTimelineError.transitionNotAvailable(
                "The rendered \(mediaDescription) transition was shorter than the requested duration."
            )
        }
        return CMTimeRange(start: available.start, duration: requested)
    }

    private static func renderJobCount(project: TrimatoProject, hasRenderSize: Bool) -> Int {
        let adjustedAudioClips = project.tracks
            .filter { $0.kind == .audio }
            .flatMap(\.clips)
            .filter { !$0.audioSettings.isNeutral }
            .count
        let audioTransitions = project.transitions.filter {
            guard $0.edge == .between, case .audio(let type) = $0.kind else { return false }
            return type != .fade
        }.count
        let videoTransitions = hasRenderSize ? project.transitions.filter {
            guard $0.edge == .between, case .video(let type) = $0.kind else { return false }
            return type != .fade
        }.count : 0
        return adjustedAudioClips + audioTransitions + videoTransitions
    }

    private static func requireAsset(_ id: UUID, in project: TrimatoProject) throws -> MediaAssetRecord {
        guard let asset = project.asset(id: id) else {
            throw ProjectCompositionError.missingMedia("an unknown clip")
        }
        return asset
    }

    @concurrent
    private static func preparedAsset(
        _ record: MediaAssetRecord,
        urls: [UUID: URL],
        purpose: ProjectCompositionPurpose,
        cache: inout [UUID: AVURLAsset],
        temporaryMediaURLs: inout [URL]
    ) async throws -> AVURLAsset {
        if let cached = cache[record.id] { return cached }
        if let generator = record.generator {
            let asset = AVURLAsset(url: try await GeneratorRenderer.ensure(generator))
            cache[record.id] = asset
            return asset
        }
        guard let url = urls[record.id] else { throw ProjectCompositionError.missingMedia(record.name) }
        if mediaSelection(for: record, purpose: purpose) == .playbackProxy,
           let cacheKey = record.proxyCacheKey {
            let fingerprint = try MediaCacheManager.sourceFingerprint(for: url)
            let proxyURL = try await MediaCacheManager.shared.ensureProxy(
                sourceURL: url,
                duration: record.duration.seconds,
                cacheKey: cacheKey,
                fingerprint: fingerprint,
                hasVideo: record.hasVideo
            )
            let asset = AVURLAsset(url: proxyURL)
            cache[record.id] = asset
            return asset
        }
        var asset = AVURLAsset(url: url)
        let isPlayable = requiresPlayabilityInspection(for: record, purpose: purpose)
            ? ((try? await asset.load(.isPlayable)) ?? false)
            : true
        if purpose == .finalExport,
           record.playbackMode == .cachedProxy || !isPlayable {
            let report = try await FFmpegMediaProbe.inspect(url: url)
            if report.isHDR {
                throw ProjectExporter.ExportError.encodingFailed("This HDR source cannot be decoded at full quality. Trimato has not substituted its playback proxy.")
            }
            let intermediateURL = try await ProjectRenderMediaManager.createIntermediate(
                sourceURL: url,
                duration: record.duration.seconds,
                width: record.naturalWidth,
                height: record.naturalHeight,
                hasVideo: record.hasVideo,
                hasAudio: record.hasAudio
            )
            temporaryMediaURLs.append(intermediateURL)
            asset = AVURLAsset(url: intermediateURL)
        } else if purpose == .preview, !isPlayable {
            let report = try await FFmpegMediaProbe.inspect(url: url)
            try FFmpegMediaProbe.validateForMP4Conversion(report)
            let proxyURL = try await ProxyMediaManager.createProxy(
                sourceURL: url,
                duration: report.duration,
                hasVideo: report.videoStream != nil,
                progress: { _ in }
            )
            temporaryMediaURLs.append(proxyURL)
            asset = AVURLAsset(url: proxyURL)
        }
        cache[record.id] = asset
        return asset
    }

    @concurrent
    private static func sourceTrack(
        for assetID: UUID,
        mediaType: AVMediaType,
        asset: AVURLAsset,
        cache: inout [UUID: CachedCompositionTrack]
    ) async throws -> AVAssetTrack? {
        if let cached = cache[assetID] { return cached.track }
        let track = mediaType == .audio
            ? try await AudioProcessingFormat.selectedTrack(in: asset)
            : try await asset.loadTracks(withMediaType: mediaType).first
        cache[assetID] = track.map(CachedCompositionTrack.available) ?? .unavailable
        return track
    }

    @concurrent
    private static func cachedDisplayTransform(
        for assetID: UUID,
        track: AVAssetTrack,
        renderSize: CGSize,
        cache: inout [UUID: CGAffineTransform]
    ) async throws -> CGAffineTransform {
        if let cached = cache[assetID] { return cached }
        let transform = try await displayTransform(for: track, renderSize: renderSize)
        cache[assetID] = transform
        return transform
    }

    @concurrent
    static func displayTransform(
        for track: AVAssetTrack,
        renderSize: CGSize
    ) async throws -> CGAffineTransform {
        let naturalSize = try await track.load(.naturalSize)
        let preferred = try await track.load(.preferredTransform)
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferred)
        let orientedSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        let scale = min(
            renderSize.width / max(orientedSize.width, 1),
            renderSize.height / max(orientedSize.height, 1)
        )
        let scaledSize = CGSize(width: orientedSize.width * scale, height: orientedSize.height * scale)
        let offsetX = (renderSize.width - scaledSize.width) / 2
        let offsetY = (renderSize.height - scaledSize.height) / 2
		return preferred
			.concatenating(CGAffineTransform(translationX: -transformed.minX, y: -transformed.minY))
			.concatenating(CGAffineTransform(scaleX: scale, y: scale))
			.concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
    }

	// The custom compositor needs a timed source to receive requests in empty
	// intervals. Reuse a short, low-resolution source at the project frame rate.
	private static func supplyGapFrames(in instructions: [AVVideoCompositionInstructionProtocol],
		asset: AVMutableComposition, rate: Double) async throws {
		let gaps = instructions.compactMap { $0 as? AVMutableVideoCompositionInstruction }.filter { $0.layerInstructions.isEmpty }
		guard !gaps.isEmpty else { return }
		var black = GeneratorDefinition()
		black.width = 128
		black.height = 128
		black.frameRate = rate
		black.duration = ProjectTime(seconds: 5)
		let source = AVURLAsset(url: try await GeneratorRenderer.ensure(black))
		guard let video = try await source.loadTracks(withMediaType: .video).first,
			let clock = asset.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
			else { throw ProjectCompositionError.cannotCreateTrack }
		let available = try await video.load(.timeRange)
		guard available.duration.isNumeric, available.duration > .zero else { throw ProjectCompositionError.cannotCreateTrack }
		for gap in gaps {
			var start = gap.timeRange.start
			while start < gap.timeRange.end {
				try Task.checkCancellation()
				let length = CMTimeMinimum(available.duration, gap.timeRange.end - start)
				try clock.insertTimeRange(CMTimeRange(start: available.start, duration: length), of: video, at: start)
				start = start + length
			}
			let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: clock)
			layer.setOpacity(0, at: gap.timeRange.start)
			gap.layerInstructions = [layer]
		}
	}

    private static func makeVideoInstructions(
        duration: ProjectTime,
        primaryTrack: AVCompositionTrack?,
        primaryTransforms: [(ProjectTimeRange, CGAffineTransform)],
        cutawayTrack: AVCompositionTrack?,
        cutawayTransforms: [(ProjectTimeRange, CGAffineTransform)],
        cutaways: [TimelineCutaway],
        additionalTracks: [(track: AVMutableCompositionTrack, transforms: [(ProjectTimeRange, CGAffineTransform)], source: TimelineTrack?)],
        transitionTracks: [(track: AVMutableCompositionTrack, range: ProjectTimeRange, sourceID: UUID)],
        transitions: [TimelineTransition],
        primaryTimelineTrack: TimelineTrack?,
		timelineTracks: [TimelineTrack], omitEmptyPrimary: Bool
    ) -> [AVVideoCompositionInstructionProtocol] {
        var boundaries = [ProjectTime.zero, duration]
        boundaries.append(contentsOf: primaryTransforms.flatMap { [$0.0.start, $0.0.end] })
        boundaries.append(contentsOf: cutaways.flatMap { [$0.start, $0.end] })
        boundaries.append(contentsOf: additionalTracks.flatMap { $0.transforms.flatMap { [$0.0.start, $0.0.end] } })
        boundaries.append(contentsOf: transitionTracks.flatMap { [$0.range.start, $0.range.end] })
        let sourceTracks = timelineTracks.filter { $0.kind == .video }
        for source in sourceTracks {
            for transition in transitions where transition.trackID == source.id {
                guard case .video(.fade) = transition.kind,
                      let id = transition.edge == .intro ? transition.trailingClipID : transition.leadingClipID,
                      let clip = source.clips.first(where: { $0.id == id }) else { continue }
                let fadeStart = transition.edge == .intro ? clip.timelineStart : clip.timelineEnd - transition.duration
                boundaries.append(contentsOf: [fadeStart, fadeStart + transition.duration])
            }
        }
        boundaries = Array(Set(boundaries.filter { $0 >= .zero && $0 <= duration })).sorted()

        return zip(boundaries, boundaries.dropFirst()).compactMap { start, end in
            guard end > start else { return nil }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = ProjectTimeRange(start: start, duration: end - start).cmTimeRange
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)

            // Replace only the transitioning track, at its original stacking position.
            // An alpha transition must not reveal a duplicate of either source beneath it.
            func transitionLayer(for sourceID: UUID?) -> AVMutableVideoCompositionLayerInstruction? {
                guard let item = transitionTracks.first(where: { $0.sourceID == sourceID && start >= $0.range.start && end <= $0.range.end }) else { return nil }
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: item.track)
                layer.setTransform(.identity, at: start.cmTime)
                return layer
            }
            let primaryTransition = transitionLayer(for: primaryTimelineTrack?.id)
			let hasPicture = primaryTransforms.contains { start >= $0.0.start && start < $0.0.end }
			let primaryLayer: AVMutableVideoCompositionLayerInstruction? = omitEmptyPrimary && !hasPicture ? nil : primaryTrack.map {
                AVMutableVideoCompositionLayerInstruction(assetTrack: $0)
            }
            if let primaryLayer,
               let transform = primaryTransforms.first(where: { start >= $0.0.start && start < $0.0.end })?.1 {
                primaryLayer.setTransform(transform, at: start.cmTime)
                applyVideoFades(to: primaryLayer, source: primaryTimelineTrack, transitions: transitions, start: start, end: end)
            }
            var layers: [AVVideoCompositionLayerInstruction] = []
            for item in additionalTracks.reversed() {
                if let transition = transitionLayer(for: item.source?.id) {
                    layers.append(transition)
                    continue
                }
                guard let transform = item.transforms.first(where: { start >= $0.0.start && start < $0.0.end })?.1 else { continue }
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: item.track)
                layer.setTransform(transform, at: start.cmTime)
                applyVideoFades(to: layer, source: item.source, transitions: transitions, start: start, end: end)
                layers.append(layer)
            }
            if let cutawayTrack,
               let cutawayTransform = cutawayTransforms.first(where: { start >= $0.0.start && start < $0.0.end })?.1 {
                let cutawayLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: cutawayTrack)
                cutawayLayer.setTransform(cutawayTransform, at: start.cmTime)
                if let cutaway = cutaways.first(where: { start >= $0.start && start < $0.end }) {
                    let source = timelineTracks.first { $0.clips.contains { $0.id == cutaway.id } }
                    if let transition = transitionLayer(for: source?.id) {
                        layers.append(transition)
                    } else {
                        applyVideoFades(to: cutawayLayer, source: source, transitions: transitions, start: start, end: end)
                        layers.append(cutawayLayer)
                    }
                } else {
                    layers.append(cutawayLayer)
                }
            }
            layers.append(contentsOf: [primaryTransition ?? primaryLayer].compactMap { $0 })
            instruction.layerInstructions = layers
            return instruction
        }
    }

    // Each instruction covers only one interval, including boundaries introduced by other tracks.
    // Continue the opacity envelope at the interval's actual position rather than restarting it.
    private static func applyVideoFades(
        to layer: AVMutableVideoCompositionLayerInstruction,
        source: TimelineTrack?, transitions: [TimelineTransition],
        start: ProjectTime, end: ProjectTime
    ) {
        guard let source else { return }
        for transition in transitions where transition.trackID == source.id {
            guard case .video(.fade) = transition.kind,
                  let id = transition.edge == .intro ? transition.trailingClipID : transition.leadingClipID,
                  let clip = source.clips.first(where: { $0.id == id }) else { continue }
            let fadeStart = transition.edge == .intro ? clip.timelineStart : clip.timelineEnd - transition.duration
            let fadeEnd = fadeStart + transition.duration
            guard start >= fadeStart, end <= fadeEnd, transition.duration.isPositive else { continue }
            let fractionStart = Float((start - fadeStart).seconds / transition.duration.seconds)
            let fractionEnd = Float((end - fadeStart).seconds / transition.duration.seconds)
            layer.setOpacityRamp(
                fromStartOpacity: transition.edge == .intro ? fractionStart : 1 - fractionStart,
                toEndOpacity: transition.edge == .intro ? fractionEnd : 1 - fractionEnd,
                timeRange: ProjectTimeRange(start: start, duration: end - start).cmTimeRange
            )
        }
    }

    private static func applyBaseAudioEnvelope(
        duration: ProjectTime,
        transitions: [TimelineTransition],
        on track: TimelineTrack,
        mutedRanges: [ProjectTimeRange],
        parameters: AVMutableAudioMixInputParameters,
        ducking: DescriptionDucking = DescriptionDucking(),
        duckedRanges: [ProjectTimeRange] = []
    ) {
        guard duration.isPositive else { return }
        let fadeRules = audioFadeRules(transitions, on: track)
        let betweenMutes = betweenTransitionMuteRanges(transitions, on: track)
        let allMutes = mutedRanges + betweenMutes
        var boundaries = [ProjectTime.zero, duration]
        boundaries.append(contentsOf: fadeRules.flatMap { [$0.range.start, $0.range.end] })
        boundaries.append(contentsOf: allMutes.flatMap { [$0.start, $0.end] })
        boundaries.append(contentsOf: ducking.boundaries(for: duckedRanges))
        boundaries = Array(Set(boundaries.filter { $0 >= .zero && $0 <= duration })).sorted()

        for (start, end) in zip(boundaries, boundaries.dropFirst()) where end > start {
            let range = ProjectTimeRange(start: start, duration: end - start)
            let isMuted = allMutes.contains { start >= $0.start && end <= $0.end }
            let activeFadeRules = fadeRules.filter {
                start >= $0.range.start && end <= $0.range.end
            }
            let startVolume = isMuted ? 0 : fadeVolume(at: start, rules: activeFadeRules) * ducking.volume(at: start, ranges: duckedRanges)
            let endVolume = isMuted ? 0 : fadeVolume(at: end, rules: activeFadeRules) * ducking.volume(at: end, ranges: duckedRanges)
            parameters.setVolumeRamp(
                fromStartVolume: startVolume,
                toEndVolume: endVolume,
                timeRange: range.cmTimeRange
            )
        }
    }

    private struct AudioFadeRule {
        let range: ProjectTimeRange
        let startVolume: Float
        let endVolume: Float
    }

    private static func audioFadeRules(
        _ transitions: [TimelineTransition],
        on track: TimelineTrack
    ) -> [AudioFadeRule] {
        transitions.compactMap { transition in
            guard case .audio(.fade) = transition.kind else { return nil }
            if transition.edge == .intro,
               let trailingID = transition.trailingClipID,
               let clip = track.clips.first(where: { $0.id == trailingID }) {
                return AudioFadeRule(
                    range: ProjectTimeRange(start: clip.timelineStart, duration: transition.duration),
                    startVolume: 0,
                    endVolume: 1
                )
            }
            if transition.edge == .outro,
               let leadingID = transition.leadingClipID,
               let clip = track.clips.first(where: { $0.id == leadingID }) {
                return AudioFadeRule(
                    range: ProjectTimeRange(start: clip.timelineEnd - transition.duration, duration: transition.duration),
                    startVolume: 1,
                    endVolume: 0
                )
            }
            return nil
        }
    }

    private static func betweenTransitionMuteRanges(
        _ transitions: [TimelineTransition],
        on track: TimelineTrack
    ) -> [ProjectTimeRange] {
        transitions.compactMap { transition in
            guard transition.edge == .between,
                  case .audio(let type) = transition.kind,
                  type != .fade,
                  let trailingID = transition.trailingClipID,
                  let trailing = track.clips.first(where: { $0.id == trailingID }) else { return nil }
            let start = max(
                trailing.timelineStart - ProjectTime(seconds: transition.duration.seconds / 2),
                .zero
            )
            return ProjectTimeRange(start: start, duration: transition.duration)
        }
    }

    private static func fadeVolume(at time: ProjectTime, rules: [AudioFadeRule]) -> Float {
        rules.reduce(Float(1)) { volume, rule in
            guard time >= rule.range.start, time <= rule.range.end else { return volume }
            let elapsed = (time - rule.range.start).seconds
            let fraction = min(max(elapsed / rule.range.duration.seconds, 0), 1)
            let value = rule.startVolume + Float(fraction) * (rule.endVolume - rule.startVolume)
            return min(volume, value)
        }
    }
}
