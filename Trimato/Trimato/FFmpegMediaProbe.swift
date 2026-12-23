import AVFoundation
import Foundation

nonisolated struct FFmpegMediaProbe {
    private nonisolated final class FrameProgressReporter: @unchecked Sendable {
        private let lock = NSLock()
        private let duration: Double
        private let progress: @MainActor @Sendable (Double) -> Void
        private var lastReportedPercent = -1
        private var lastDeliveredPercent = -1
        private var isFinished = false

        init(duration: Double, progress: @escaping @MainActor @Sendable (Double) -> Void) {
            self.duration = duration
            self.progress = progress
        }

        func receive(_ line: String) {
            guard let timestamp = Double(line.trimmingCharacters(in: .whitespacesAndNewlines)),
                  timestamp.isFinite else { return }
            let percent = min(max(Int((timestamp / duration * 100).rounded(.down)), 0), 99)
            lock.lock()
            guard percent > lastReportedPercent else {
                lock.unlock()
                return
            }
            lastReportedPercent = percent
            lock.unlock()
            Task { @MainActor [weak self] in
                guard let self, self.shouldDeliver(percent) else { return }
                self.progress(Double(percent) / 100)
            }
        }

        func finish() {
            lock.lock()
            isFinished = true
            lock.unlock()
        }

        private func shouldDeliver(_ percent: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !isFinished, percent > lastDeliveredPercent else { return false }
            lastDeliveredPercent = percent
            return true
        }
    }

    struct Report: Decodable, Equatable {
        struct Stream: Decodable, Equatable {
            let codecType: String?
            let codecName: String?
            let codecTag: String?
            let colorPrimaries: String?
            let colorSpace: String?
            let sideData: [SideData]?
            let codecLongName: String?
            let pixelFormat: String?
            let colorTransfer: String?
            let width: Int?
            let height: Int?
			let startTime: String?
			let duration: String?
			var endSeconds: Double? {
				guard let length = Double(duration ?? ""), length.isFinite, length >= 0,
					let start = Double(startTime ?? "0"), start.isFinite else { return nil }
				return start + length
			}
            let averageFrameRate: String?
            let sampleRate: String?
			let bitRate: String?
            let sampleFormat: String?
            let channels: Int?
            let channelLayout: String?

			var displaySize: CGSize? {
				guard let width, let height, width > 0, height > 0 else { return nil }
				let turns = sideData?.compactMap(\.rotation).first ?? 0
				return turns % 180 == 0 ? CGSize(width: width, height: height) : CGSize(width: height, height: width)
			}

			struct SideData: Decodable, Equatable {
				var rotation: Int?
                let type: String?
                let dolbyVisionProfile: Int?
                enum CodingKeys: String, CodingKey {
                    case type = "side_data_type"
					case rotation
					case dolbyVisionProfile = "dv_profile"
                }
            }

            init(
                codecType: String? = nil,
                codecName: String? = nil,
                codecLongName: String? = nil,
                codecTag: String? = nil,
                colorPrimaries: String? = nil,
                colorSpace: String? = nil,
                sideData: [SideData]? = nil,
                pixelFormat: String? = nil,
                colorTransfer: String? = nil,
                width: Int? = nil,
                height: Int? = nil,
				startTime: String? = nil,
				duration: String? = nil,
                averageFrameRate: String? = nil,
                sampleRate: String? = nil,
				bitRate: String? = nil,
                sampleFormat: String? = nil,
                channels: Int? = nil,
                channelLayout: String? = nil
            ) {
                self.codecType = codecType
                self.codecName = codecName
                self.codecTag = codecTag
                self.colorPrimaries = colorPrimaries
                self.colorSpace = colorSpace
                self.sideData = sideData
                self.codecLongName = codecLongName
                self.pixelFormat = pixelFormat
                self.colorTransfer = colorTransfer
                self.width = width
                self.height = height
				self.startTime = startTime
				self.duration = duration
                self.averageFrameRate = averageFrameRate
                self.sampleRate = sampleRate
				self.bitRate = bitRate
                self.sampleFormat = sampleFormat
                self.channels = channels
                self.channelLayout = channelLayout
            }

            enum CodingKeys: String, CodingKey {
                case codecType = "codec_type"
                case codecName = "codec_name"
                case codecTag = "codec_tag_string"
                case colorPrimaries = "color_primaries"
                case colorSpace = "color_space"
                case sideData = "side_data_list"
                case codecLongName = "codec_long_name"
                case pixelFormat = "pix_fmt"
                case colorTransfer = "color_transfer"
                case width
                case height
				case startTime = "start_time"
				case duration
                case averageFrameRate = "avg_frame_rate"
                case sampleRate = "sample_rate"
				case bitRate = "bit_rate"
                case sampleFormat = "sample_fmt"
                case channels
                case channelLayout = "channel_layout"
            }
        }

        struct Format: Decodable, Equatable {
            struct Tags: Decodable, Equatable {
                let encoder: String?
            }

            let duration: String?
            let formatName: String?
            let formatLongName: String?
            let tags: Tags?

            init(
                duration: String? = nil,
                formatName: String? = nil,
                formatLongName: String? = nil,
                tags: Tags? = nil
            ) {
                self.duration = duration
                self.formatName = formatName
                self.formatLongName = formatLongName
                self.tags = tags
            }

            enum CodingKeys: String, CodingKey {
                case duration
                case formatName = "format_name"
                case formatLongName = "format_long_name"
                case tags
            }
        }

        struct TechnicalDetails: Equatable, Sendable {
            let container: String?
            let videoCodec: String?
            let audioCodec: String?
            let encoder: String?
        }

        let streams: [Stream]
        let format: Format?

        var videoStream: Stream? { streams.first { $0.codecType == "video" } }
		var audioStreams: [Stream] { streams.filter { $0.codecType == "audio" } }
		var editingAudioIndex: Int { AudioProcessingFormat.editingIndex(in: audioStreams) }
		var audioStream: Stream? {
			let tracks = audioStreams
			return tracks.isEmpty ? nil : tracks[AudioProcessingFormat.editingIndex(in: tracks)]
		}
        var hasAudio: Bool { streams.contains { $0.codecType == "audio" } }
        var duration: Double { Double(format?.duration ?? "") ?? 0 }

        var technicalDetails: TechnicalDetails {
            TechnicalDetails(
                container: useful(format?.formatLongName) ?? useful(format?.formatName),
                videoCodec: codecDescription(videoStream),
                audioCodec: codecDescription(audioStream),
                encoder: useful(format?.tags?.encoder)
            )
        }

        var frameRate: Double? {
            guard let raw = videoStream?.averageFrameRate else { return nil }
            let parts = raw.split(separator: "/", maxSplits: 1).compactMap { Double($0) }
            if parts.count == 2, parts[1] != 0 { return parts[0] / parts[1] }
            return Double(raw)
        }

        var isHDR: Bool {
            guard let transfer = videoStream?.colorTransfer?.lowercased() else { return false }
            return transfer == "smpte2084" || transfer == "arib-std-b67"
        }

        var hasAlpha: Bool {
            guard let pixelFormat = videoStream?.pixelFormat?.lowercased() else { return false }
            return pixelFormat.contains("yuva") || pixelFormat.contains("rgba") ||
                pixelFormat.contains("bgra") || pixelFormat.contains("argb") ||
                pixelFormat.contains("abgr") || pixelFormat.contains("gbrap")
        }

        private func codecDescription(_ stream: Stream?) -> String? {
            useful(stream?.codecLongName) ?? useful(stream?.codecName)
        }

        private func useful(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
    }

    @concurrent
    static func inspect(url: URL) async throws -> Report {
        let result = try await FFmpegRunner.run(tool: .ffprobe, arguments: [
            "-v", "error",
            "-show_streams",
            "-show_format",
            "-of", "json",
            url.path
        ])
        do {
            let report = try JSONDecoder().decode(Report.self, from: result.standardOutput)
            guard report.videoStream != nil || report.hasAudio else {
                throw MediaSourceError.noMediaTracks
            }
            return report
        } catch let error as MediaSourceError {
            throw error
        } catch {
            throw MediaSourceError.unreadable("The selected media's technical information could not be read.")
        }
    }

    @concurrent
    static func frameTimestamps(
        url: URL,
        duration: Double? = nil,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> [CMTime] {
        let data = try await MediaAnalysisCache.shared.value(source: url, kind: "frame-index-v2") {
            let timestamps = try await uncachedFrameTimestamps(url: url, duration: duration, progress: progress)
            guard !timestamps.isEmpty else { throw AnalysisError.emptyFrameIndex }
            return try JSONEncoder().encode(timestamps.map { FrameStamp(value: $0.value, timescale: $0.timescale) })
        }
        return try JSONDecoder().decode([FrameStamp].self, from: data).map { CMTime(value: $0.value, timescale: $0.timescale) }
    }

    private struct FrameStamp: Codable { let value: Int64; let timescale: Int32 }

    @concurrent
    private static func uncachedFrameTimestamps(url: URL, duration: Double?, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [CMTime] {
        if let progress { await progress(0) }
        let progressReporter: FrameProgressReporter?
        if let duration, duration.isFinite, duration > 0, let progress {
            progressReporter = FrameProgressReporter(duration: duration, progress: progress)
        } else {
            progressReporter = nil
        }
        let result = try await FFmpegRunner.run(tool: .ffprobe, arguments: [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_frames",
            "-show_entries", "frame=best_effort_timestamp_time",
            "-of", "default=noprint_wrappers=1",
            url.path
        ], outputLine: { line in
            if let time = Self.frameTimestamp(in: line) { progressReporter?.receive(String(time)) }
        })
        let seconds: [Double] = String(decoding: result.standardOutput, as: UTF8.self)
            .split(whereSeparator: \Character.isNewline)
            .compactMap { Self.frameTimestamp(in: String($0)) }
        guard zip(seconds, seconds.dropFirst()).allSatisfy({ $0 < $1 }) else { throw AnalysisError.emptyFrameIndex }
        progressReporter?.finish()
        if let progress {
            await progress(1)
        }
        guard let first = seconds.first else { return [] }
        return seconds.map { timestamp in
            CMTime(seconds: max(timestamp - first, 0), preferredTimescale: 1_000_000)
        }
    }

    static func frameTimestamp(in line: String) -> Double? {
        let prefix = "best_effort_timestamp_time="
        guard line.hasPrefix(prefix), let value = Double(line.dropFirst(prefix.count)), value.isFinite else { return nil }
        return value
    }

    static func validateForMP4Conversion(_ report: Report) throws {
        if report.isHDR { throw MediaSourceError.unsupportedHDR }
        if report.hasAlpha { throw MediaSourceError.unsupportedAlpha }
    }
}
