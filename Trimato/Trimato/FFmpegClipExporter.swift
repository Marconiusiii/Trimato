import AVFoundation
import Foundation

struct FFmpegClipExporter {
    static func arguments(
        sourceURL: URL,
        timeRange: CMTimeRange,
        outputURL: URL
    ) -> [String] {
        arguments(
            sourceURL: sourceURL,
            sourceRanges: [timeRange],
            hasAudio: true,
            outputURL: outputURL
        )
    }

    static func arguments(
        sourceURL: URL,
        sourceRanges: [CMTimeRange],
        hasAudio: Bool,
        outputURL: URL,
		format: ExportFormat = .h264MP4,
		audioIndex: Int = 0,
		audioRate: Int = 48000,
		configuration: AudioProcessingFormat? = nil, sourceChannels: Int = 2, kbps: Int = 0,
		videoFilters: [String] = [], changeRate: Bool = false
    ) -> [String] {
		var conversion = ""
		var encoding = encodingArguments(format: format, hasAudio: hasAudio)
		if let configuration {
			if configuration.channels != sourceChannels {
				conversion = ",aformat=sample_fmts=fltp," + (configuration.channels == 1
					? "pan=mono|c0=0.5*c0+0.5*c1" : "pan=stereo|c0=c0|c1=c0")
			}
			encoding += ["-ar", String(Int(configuration.sampleRate)), "-ac", String(configuration.channels)]
			if let index = encoding.firstIndex(of: "-b:a") { encoding[index + 1] = "\(kbps)k" }
		}
		let aligned = configuration == nil ? AudioProcessingFormat.alignedInput
			: "aresample=\(audioRate):" + AudioProcessingFormat.alignment
		if let configuration { conversion += ",aresample=\(Int(configuration.sampleRate))" }
		guard sourceRanges.count != 1 else {
            let timeRange = sourceRanges[0]
            let start = max(CMTimeGetSeconds(timeRange.start), 0)
            let duration = max(CMTimeGetSeconds(timeRange.duration), 0)
            var result = [
                "-hide_banner", "-nostdin", "-y",
                "-ss", String(format: "%.6f", start),
                "-i", sourceURL.path,
                "-t", String(format: "%.6f", duration)
            ]
            if !format.isAudioOnly { result += ["-map", "0:v:0"] }
			if !videoFilters.isEmpty { result += ["-vf", videoFilters.joined(separator: ",")] }
			if hasAudio { result += ["-map", "0:a:\(audioIndex)?", "-af", aligned + conversion] }
            result += ["-sn", "-dn"]
			result += encoding
            if format.supportsFastStart { result += ["-movflags", "+faststart"] }
            result += ["-progress", "pipe:1", "-nostats", outputURL.path]
            return result
        }

        var filters: [String] = []
		let hasVideo = !format.isAudioOnly
		var cursor = CMTime.zero
		var videoInputs = ""
		var audioInputs = ""
		for (index, range) in sourceRanges.enumerated() {
			let start = max(range.start.seconds, 0)
			let duration = max(range.duration.seconds, 0)
			if hasVideo {
				// Keep the source frame's distance from the cut. The first
				// frame after a fractional cut need not be exactly on it.
				let offset = ((cursor - range.start).seconds * 1_000_000).rounded()
				let timing = hasAudio ? "settb=AVTB,setpts=PTS+(\(Int64(offset)))" : "setpts=PTS-STARTPTS"
				filters.append("[0:v:0]trim=start=\(self.format(start)):duration=\(self.format(duration)),\(timing)[v\(index)]")
				videoInputs += "[v\(index)]"
			}
			if hasAudio {
				let window = AudioProcessingFormat.window(start: start, length: duration, rate: audioRate)
				filters.append("[0:a:\(audioIndex)]\(aligned),\(window)[a\(index)]")
				audioInputs += "[a\(index)]"
			}
			cursor = cursor + range.duration
		}
		if hasVideo {
			let join = hasAudio ? "interleave=n=\(sourceRanges.count):duration=longest" : "concat=n=\(sourceRanges.count):v=1:a=0"
			filters.append(videoInputs + ([join] + videoFilters).joined(separator: ",") + "[v]")
		}
		if hasAudio { filters.append(audioInputs + "concat=n=\(sourceRanges.count):v=0:a=1\(conversion)[a]") }

        var result = [
            "-hide_banner", "-nostdin", "-y",
            "-i", sourceURL.path,
            "-filter_complex", filters.joined(separator: ";")
        ]
        if hasVideo { result += ["-map", "[v]"] }
        if hasAudio { result += ["-map", "[a]"] }
		if hasVideo && hasAudio && !changeRate { result += ["-fps_mode", "passthrough", "-enc_time_base:v", "filter"] }
        result += ["-sn", "-dn"]
		result += encoding
        if format.supportsFastStart { result += ["-movflags", "+faststart"] }
        result += ["-progress", "pipe:1", "-nostats", outputURL.path]
        return result
    }

    private static func encodingArguments(
        format: ExportFormat,
        hasAudio: Bool
    ) -> [String] {
        switch format {
        case .compactMP4:
            var result = ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-tag:v", "avc1", "-profile:v", "high"]
            if hasAudio { result += ["-c:a", "aac", "-b:a", "160k"] }
            return result
        case .h264MP4, .h264QuickTime:
            var result = ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-tag:v", "avc1"]
            if hasAudio { result += ["-c:a", "aac", "-b:a", "320k"] }
            return result
        case .hevcMP4, .hevcMovie:
            var result = ["-c:v", "hevc_videotoolbox", "-allow_sw", "1", "-tag:v", "hvc1"]
            if hasAudio { result += ["-c:a", "aac", "-b:a", "320k"] }
            return result
		case .proRes4444:
			return ["-c:v", "prores_ks", "-profile:v", "4", "-pix_fmt", "yuva444p10le", "-alpha_bits", "16"]
				+ (hasAudio ? ["-c:a", "pcm_s24le"] : [])
		case .proRes422LT, .proRes422, .proRes422HQ:
            let profile = format == .proRes422LT ? "1" : format == .proRes422 ? "2" : "3"
            var result = ["-c:v", "prores_ks", "-profile:v", profile, "-pix_fmt", "yuv422p10le"]
            if hasAudio { result += ["-c:a", "pcm_s24le"] }
            return result
        case .m4a:
            return ["-vn", "-c:a", "aac", "-b:a", "320k"]
        case .m4aAppleLossless:
            return ["-vn", "-c:a", "alac"]
        case .flac:
            return ["-vn", "-c:a", "flac"]
        case .wav:
            return ["-vn", "-c:a", "pcm_s16le"]
        case .wav24:
            return ["-vn", "-c:a", "pcm_s24le"]
        case .original:
            return []
        }
    }

    private static func format(_ seconds: Double) -> String {
        String(format: "%.6f", seconds)
    }

    static func export(
        sourceURL: URL,
        timeRange: CMTimeRange,
        to outputURL: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        try ExportFileCommit.protectSources([sourceURL], destination: outputURL)
        let report = try await FFmpegMediaProbe.inspect(url: sourceURL)
        try await export(
            sourceURL: sourceURL,
            sourceRanges: [timeRange],
            hasAudio: report.hasAudio,
            to: outputURL,
            progress: progress
        )
    }

    static func export(
        sourceURL: URL,
        sourceRanges: [CMTimeRange],
        hasAudio: Bool,
        format: ExportFormat = .h264MP4,
        to outputURL: URL,
        audioMode: ExportAudioMode = .preserveSpatial,
		settings: AudioExportSettings = .automatic,
		video: VideoExportSettings = .automatic,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        if format.isAudioOnly && !hasAudio {
            throw ProjectExporter.ExportError.noAudio
        }
        if try await SpatialAudioPlan.detect(in: AVURLAsset(url: sourceURL)) {
            try await ClipExporter.export(asset: AVURLAsset(url: sourceURL), sourceRanges: sourceRanges,
				sourceContentType: nil, format: format, to: outputURL, preserveSpatialAudio: audioMode == .preserveSpatial, settings: settings, video: video, progress: progress)
            return
        }
		var videoBitRate: Int?
		var videoFilters: [String] = []
		let report = try await FFmpegMediaProbe.inspect(url: sourceURL)
		if !format.isAudioOnly {
			if video != .automatic || format == .compactMP4 {
				guard let source = report.videoStream?.displaySize else { throw ExportFailure.unreadable }
				let size = video.size(source)
				let rate = video.fps > 0 ? video.fps : (report.frameRate ?? 30)
				if video != .automatic && !VideoExportCapabilities.supports(format, size: size, fps: rate) {
					throw ExportFailure.videoConfiguration
				}
				if format == .proRes4444 && !video.transparency && report.hasAlpha {
					videoFilters += ["format=gbrap16le", "premultiply=inplace=1", "format=gbrp16le"]
				}
				if video.resolution > 0 { videoFilters += ["scale=\(Int(size.width)):\(Int(size.height)):flags=lanczos", "setsar=1"] }
				if video.fps > 0 {
					let interval = VideoExportSettings.interval(video.fps)
					videoFilters.append("fps=\(interval.timescale)/\(interval.value)")
				}
				videoBitRate = video.target(format, size: size, rate: rate)
			}
            if report.isHDR {
                try await ClipExporter.export(asset: AVURLAsset(url: sourceURL), sourceRanges: sourceRanges,
					sourceContentType: nil, format: format, to: outputURL, settings: settings, video: video, progress: progress)
                return
            }
        }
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
        let duration = sourceRanges.reduce(0) { $0 + max(CMTimeGetSeconds($1.duration), 0) }

		let choice = settings.applicable(to: format)
		let channels = report.audioStream?.channels ?? 0
		var configuration: AudioProcessingFormat?
		if choice != .automatic && hasAudio {
			guard let rate = Double(report.audioStream?.sampleRate ?? "") else { throw ExportFailure.audioConfiguration }
			configuration = try choice.resolve(.init(sampleRate: rate, channels: channels), format: format)
		}
		var exportArguments = arguments(sourceURL: sourceURL, sourceRanges: sourceRanges,
            hasAudio: hasAudio, outputURL: temporaryURL, format: format,
			audioIndex: report.editingAudioIndex, audioRate: Int(report.audioStream?.sampleRate ?? "") ?? 48000,
			configuration: configuration, sourceChannels: channels, kbps: choice.kbps,
			videoFilters: videoFilters, changeRate: video.fps > 0)
		if let videoBitRate {
			exportArguments.insert(contentsOf: ["-b:v", String(videoBitRate)], at: exportArguments.count - 1)
        }
        do {
            _ = try await FFmpegRunner.run(
                tool: .ffmpeg,
                arguments: exportArguments,
                progress: { progress(min($0, 0.99)) },
                expectedDuration: duration
            )
        } catch let error as FFmpegCommandError where error.isVideoToolboxUnavailable {
			ExportReport.current?.failure(error)
			throw ExportFailure.cannotEncode
        }
        try Task.checkCancellation()

        try await ExportOutputValidator.validate(temporaryURL, duration: duration,
			video: !format.isAudioOnly, audio: hasAudio || format.isAudioOnly, configuration: configuration, format: format,
			videoSettings: video, expectedSize: report.videoStream?.displaySize.map(video.size))
        try ExportFileCommit.commit(temporaryURL, to: outputURL)
        progress(1)
    }
}
