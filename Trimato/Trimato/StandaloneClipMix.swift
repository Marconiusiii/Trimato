import AVFoundation
import Foundation

nonisolated struct StandaloneClipMix: Codable, Equatable, Sendable {
    var track = TrackMixSettings.neutral
    var masterVolumeDB = 0.0
    var isMuted = false

    static let neutral = Self()

    var normalized: Self {
        Self(track: track.normalized, masterVolumeDB: TrackMixSettings.bounded(masterVolumeDB, -60...12, fallback: 0),
             isMuted: isMuted)
    }

    var matrix: StereoMixMatrix { track.matrix(masterDB: masterVolumeDB, silent: isMuted) }

    static func makeAudioMix(track: AVAssetTrack, processor: TrackMixProcessor) throws -> AVAudioMix {
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = try processor.makeTap()
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    func audioMix(for asset: AVAsset) async throws -> AVAudioMix {
        guard let track = try await AudioProcessingFormat.selectedTrack(in: asset) else {
            throw ProjectExporter.ExportError.noAudio
        }
        return try Self.makeAudioMix(track: track, processor: TrackMixProcessor(trackID: UUID(), matrix: matrix))
    }

    @concurrent
	func exportAudio(asset: AVAsset, range: CMTimeRange, format: ExportFormat, to output: URL, settings: AudioExportSettings = .automatic,
                     progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        let mix = try await audioMix(for: asset)
        try await AudioOnlyExporter.export(asset: asset, audioMix: mix, timeRange: range,
											format: format, to: output, settings: settings, progress: progress)
    }

    /// Prepare a stereo base once, so moving a control during playback only
    /// changes the tap's matrix. Mono maps to both channels before panning.
    @concurrent
    static func stereoAsset(_ asset: AVAsset, progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> (asset: AVAsset, file: URL?) {
        guard let track = try await AudioProcessingFormat.selectedTrack(in: asset) else {
            throw ProjectExporter.ExportError.noAudio
        }
        let format = try await AudioProcessingFormat.inspect(tracks: [track], stereoMix: false)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if format.channels == 2, tracks.count == 1 { return (asset, nil) }
        let directory = try TemporaryMediaSession.directory(named: "TrimatoStandaloneMix")
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        do {
            // The shared exporter uses stereo when an audio mix is supplied.
            try await AudioOnlyExporter.export(asset: asset, audioMix: AVMutableAudioMix(), timeRange: nil,
                                               format: .wav24, to: file, progress: progress)
            try Task.checkCancellation()
            let stereo = AVURLAsset(url: file)
            guard let stereoTrack = try await AudioProcessingFormat.selectedTrack(in: stereo),
                  try await AudioProcessingFormat.inspect(tracks: [stereoTrack], stereoMix: false).channels == 2 else {
                throw AudioPreviewPlaybackError.unavailable
            }
            return (stereo, file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}
