import AppKit
import AVFoundation
@testable import Trimato

@main struct VocalIsolationCheck {
    static func main() async throws {
        precondition(NSApp == nil)
        setbuf(stdout, nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vocal-check-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try VocalIsolation.modelURL()
        precondition(Bundle.main.url(forResource: "RNNoise-LICENSE", withExtension: "txt") != nil)
        func floats(_ data: Data) -> [Float] {
            data.withUnsafeBytes { bytes in
                stride(from: 0, to: bytes.count, by: 4).map {
                    Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
                }
            }
        }
        func samples(_ source: URL, mono: Bool = false) async throws -> [Float] {
            var args = ["-v", "error", "-nostdin", "-i", source.path, "-map", "0:a:0"]
            if mono { args += ["-af", "pan=mono|c0=c0"] }
            args += ["-f", "f32le", "-"]
            return floats(try await FFmpegRunner.run(tool: .ffmpeg, arguments: args).standardOutput)
        }
        func mse(_ a: [Float], _ b: [Float]) -> Double {
            precondition(a.count == b.count, "Sample count \(a.count) != \(b.count)")
            return zip(a, b).reduce(0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(a.count)
        }
        let filter = ClipFilter(kind: .vocalIsolation)
        precondition(filter.kind.isAudio && filter.value("mix") == 100)
        let decoded = try JSONDecoder().decode(ClipFilter.self, from: JSONEncoder().encode(filter))
        precondition(decoded == filter)
        for mix in [-1.0, 101, .nan] {
            var bad = filter; bad.values["mix"] = mix
            do { try bad.validate(); fatalError("Invalid mix accepted") } catch { }
        }
        for rate in [32000, 44100, 48000, 96000] {
            for channels in [1, 2] {
                let source = directory.appendingPathComponent("noise-\(rate)-\(channels).wav")
                let channelGraph = channels == 2 ? "pan=stereo|c0=c0|c1=0*c0" : "anull"
                _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
                    "-v", "error", "-f", "lavfi", "-i", "anoisesrc=amplitude=0.05:duration=2.013:seed=7:r=\(rate)",
                    "-af", channelGraph, "-c:a", "pcm_f32le", source.path
                ])
                let original = try await samples(source)
                var outputs: [[Float]] = []
                for mix in [0.0, 50, 100] {
                    var effect = filter; effect.values["mix"] = mix
                    let output = try await ClipFilterRenderer.render(source: source, filters: [effect], audio: true, duration: 2.013)
                    defer { try? FileManager.default.removeItem(at: output) }
                    let probe = try await FFmpegMediaProbe.inspect(url: output)
                    precondition(probe.audioStream?.sampleRate == String(rate) && probe.audioStream?.channels == channels)
                    let actual = try await samples(output)
                    precondition(actual.count == original.count && actual.allSatisfy(\.isFinite))
                    outputs.append(actual)
                    if channels == 2 {
                        precondition(stride(from: 1, to: actual.count, by: 2).allSatisfy { abs(actual[$0]) < 1e-7 }, "Channel leakage")
                    }
                }
                precondition(mse(original, outputs[0]) < 1e-12, "Zero mix changed audio")
                let expectedHalf = zip(original, outputs[2]).map { ($0 + $1) / 2 }
                precondition(mse(expectedHalf, outputs[1]) < 1e-12, "Mix was not an aligned linear blend")
                let originalEnergy = original.reduce(0.0) { $0 + Double($1 * $1) }
                let reducedEnergy = outputs[2].reduce(0.0) { $0 + Double($1 * $1) }
                precondition(reducedEnergy < originalEnergy * 0.25, "Model did not suppress noise")
                print("PASS: \(rate) Hz, \(channels) channels, exact duration, zero/half/full mix, channel independence, useful suppression")
                if rate == 48000 && channels == 1 {
                    var disabled = filter; disabled.enabled = false
                    let bypass = try await ClipFilterRenderer.render(source: source, filters: [disabled], audio: true, duration: 2.013)
                    defer { try? FileManager.default.removeItem(at: bypass) }
                    let bypassSamples = try await samples(bypass)
                    precondition(mse(bypassSamples, original) < 1e-12)
                    let segment = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 2.013)))
                    let record = MediaAssetRecord(name: "Dialogue", originalPath: source.path,
                        duration: ProjectTime(seconds: 2.013), hasAudio: true, sourceEdit: [segment])
                    var project = TrimatoProject()
                    _ = project.putRecording(record, at: .zero)
                    let trackID = project.tracks.first(where: { $0.kind == .audio })!.id
                    try project.setTrackEffects(trackID: trackID, filters: [filter], applying: [.vocalIsolation])
                    let restored = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(project))
                    let audition = try restored.cuttingBoardPreview(trackID: trackID)
                    for (name, selected) in [("preview", audition), ("export", restored)] {
                        let result = try await ProjectCompositionBuilder.build(project: selected, mediaURLs: [record.id: source],
                            purpose: name == "preview" ? .preview : .finalExport)
                        defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
                        let destination = directory.appendingPathComponent(name + ".wav")
                        try await AudioOnlyExporter.export(asset: result.playbackAsset, audioMix: result.audioMix,
                            timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 2.013, preferredTimescale: 48000)),
                            format: .wav24, to: destination, progress: { _ in })
                        let actual = try await samples(destination, mono: true)
                        precondition(mse(actual, outputs[2]) < 1e-8, "Track \(name) mismatch")
                    }
                    let selection = [SourceSegment(sourceRange: ProjectTimeRange(start: ProjectTime(seconds: 0.25), duration: ProjectTime(seconds: 1)))]
                    let excerpt = try await ClipFilterRenderer.render(source: source, filters: [filter], audio: true, duration: 1, segments: selection)
                    defer { try? FileManager.default.removeItem(at: excerpt) }
                    let excerptSamples = try await samples(excerpt)
                    precondition(mse(excerptSamples, Array(outputs[2][12000..<60000])) < 1e-10, "Cut lost processing history")
                    let combined = try await ClipFilterRenderer.render(source: source,
                        filters: [ClipFilter(kind: .backgroundNoise), filter, ClipFilter(kind: .matchLoudness), ClipFilter(kind: .plateReverb)], audio: true, duration: 2.013)
                    defer { try? FileManager.default.removeItem(at: combined) }
                    let combinedSamples = try await samples(combined)
                    precondition(combinedSamples.count == original.count && combinedSamples.allSatisfy(\.isFinite))
                    print("PASS: bypass, project persistence, track preview/export parity, selected-range history, combined noise/loudness/plate chain")
                }
                // Inspect the production compensation path with the RNN itself
                // bypassed, so signal alignment can be measured without denoising.
                let tone = directory.appendingPathComponent("tone-\(rate)-\(channels).wav")
                _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i",
                    "sine=frequency=440:sample_rate=\(rate):duration=0.123", "-ac", String(channels), "-c:a", "pcm_f32le", tone.path])
                let graph = VocalIsolation.processingGraph(filter: filter, sampleRate: rate, model: model)
                    .replacingOccurrences(of: ":mix=1", with: ":mix=0")
                let result = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-i", tone.path, "-af", graph, "-f", "f32le", "-"])
                let originalTone = try await samples(tone)
                let compensated = floats(result.standardOutput)
                precondition(originalTone.count == compensated.count)
                // Rate conversion rings at an abruptly cut sine-wave edge.
                // Check alignment away from those boundaries; at 48 kHz the
                // entire signal, including the final samples, must match.
                let margin = rate == 48000 ? 0 : 100 * channels
                precondition(mse(Array(originalTone[margin..<originalTone.count - margin]),
                    Array(compensated[margin..<compensated.count - margin])) < 1e-10, "Timing compensation failed")
            }
        }
        let oddModel = directory.appendingPathComponent("model with 'quotes': commas, [brackets]; and \\slash.rnnn")
        try FileManager.default.copyItem(at: model, to: oddModel)
        let oddGraph = VocalIsolation.processingGraph(filter: filter, sampleRate: 48000, model: oddModel)
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", "0.1", "-af", oddGraph, "-f", "null", "-"])
        let badURL = directory.appendingPathComponent("Broken.bundle")
        try FileManager.default.createDirectory(at: badURL, withIntermediateDirectories: true)
        try Data("broken model".utf8).write(to: badURL.appendingPathComponent("rnnoise-std.rnnn"))
        let badBundle = Bundle(url: badURL)!
        do { _ = try VocalIsolation.modelURL(bundle: badBundle); fatalError("Corrupt model accepted") } catch { }
        try FileManager.default.removeItem(at: badURL.appendingPathComponent("rnnoise-std.rnnn"))
        do { _ = try VocalIsolation.modelURL(bundle: badBundle); fatalError("Missing model accepted") } catch { }
        let cancelSource = directory.appendingPathComponent("noise-48000-1.wav")
        let cancelled = Task { try await ClipFilterRenderer.render(source: cancelSource, filters: [filter], audio: true, duration: 2.013) }
        cancelled.cancel()
        do { _ = try await cancelled.value; fatalError("Cancelled render completed") } catch is CancellationError { }
        precondition(NSApp == nil)
        print("PASS: short-clip timing, model paths with special characters, corrupt/missing model errors, cancellation, bundled model/license. No app or audio playback.")
    }
}
