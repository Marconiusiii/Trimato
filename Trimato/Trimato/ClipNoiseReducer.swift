import Foundation

nonisolated enum ClipNoiseReducer {
    static func graph(source: URL, preceding: [String], filter: ClipFilter) async throws -> String {
        guard filter.detectsNoiseAutomatically else { return filter.graph }
        // Measure short windows after preceding EQ, without changing the render's
        // rate, channels, or duration. A low percentile favors pauses over speech;
        // digital silence is excluded so it cannot conceal audible room noise.
        let prefix = preceding.isEmpty ? "anull" : preceding.joined(separator: ",")
        let analysis = prefix + ",aresample=48000,asetnsamples=n=9600:p=0,"
            + "astats=metadata=1:reset=1:measure_perchannel=none:measure_overall=RMS_level,"
            + "ametadata=print:key=lavfi.astats.Overall.RMS_level:file=-"
        let result = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
            "-v", "error", "-nostdin", "-i", source.path, "-map", "0:a:0",
            "-af", analysis, "-f", "null", "-"
        ])
        let text = String(decoding: result.standardOutput, as: UTF8.self)
        let readings = text.split(separator: "\n").filter { $0.hasPrefix("lavfi.astats.Overall.RMS_level=") }
        guard !readings.isEmpty else {
            throw MediaSourceError.unreadable("Reduce Background Noise could not measure the noise level. Turn off Detect background noise level automatically and set Background Noise Level manually.")
        }
        let levels = readings.compactMap { Double($0.split(separator: "=").last ?? "") }
            .filter { $0.isFinite && $0 > -90 }.sorted()
        guard !levels.isEmpty else { return "anull" }
        // Leave 3 dB of margin to reduce damage to quieter speech. FFmpeg's
        // supported noise floor is -80...-20 dB; smooth adjacent spectral gains
        // to limit isolated tonal artifacts.
        let floor = min(-20, max(-80, levels[Int(Double(levels.count - 1) * 0.1)] - 3))
        var measured = filter
        measured.values["noiseFloor"] = floor
        return measured.graph
    }
}
