import AppKit
import AVFoundation
@testable import Trimato

// Run as a command-line process. Never create an application, window, or player.
@main struct NoiseReductionCheck {
    static func main() async throws {
        precondition(NSApp == nil)
        setbuf(stdout, nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("noise-check-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func samples(_ source: URL) async throws -> [Float] {
            let result = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
                "-v", "error", "-nostdin", "-i", source.path, "-map", "0:a:0",
                "-af", "pan=mono|c0=c0", "-ar", "48000", "-f", "f32le", "-"
            ])
            return result.standardOutput.withUnsafeBytes { bytes in
                stride(from: 0, to: bytes.count, by: 4).map {
                    Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
                }
            }
        }
        func power(_ data: [Float], _ start: Double, _ end: Double) -> Double {
            let range = Int(start * 48000)..<min(data.count, Int(end * 48000))
            return data[range].reduce(0) { $0 + Double($1) * Double($1) } / Double(range.count)
        }
        let filter = ClipFilter(kind: .backgroundNoise)
        // Simulate an older project's absent optional detection setting.
        let saved = try JSONEncoder().encode(filter)
        let restored = try JSONDecoder().decode(ClipFilter.self, from: saved)
        precondition(restored.detectsNoiseAutomatically && restored.value("amount") == 12)
        var manual = filter
        manual.automaticNoiseDetection = false
        manual.values["noiseFloor"] = -32
        manual.values["amount"] = 18
        let restoredManual = try JSONDecoder().decode(ClipFilter.self, from: JSONEncoder().encode(manual))
        precondition(restoredManual == manual && !restoredManual.detectsNoiseAutomatically)
        for invalid in [-81.0, -19, .nan] {
            var bad = filter; bad.values["noiseFloor"] = invalid
            do { try bad.validate(); fatalError("Invalid noise floor accepted") } catch { }
        }
        for amplitude in [0.006, 0.05, 0.15] {
            for channels in [1, 2] {
                let source = directory.appendingPathComponent("source-\(amplitude)-\(channels).wav")
                // Noise plus speech-like harmonics with pauses; no playback.
                let expression = "if(between(t,1,3),0.12*sin(2*PI*200*t)+0.06*sin(2*PI*400*t)+0.03*sin(2*PI*800*t),0)"
                _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: [
                    "-v", "error", "-nostdin", "-f", "lavfi", "-i", "anoisesrc=amplitude=\(amplitude):duration=4:seed=7:r=48000",
                    "-f", "lavfi", "-i", "aevalsrc='\(expression)':s=48000:d=4",
                    "-filter_complex", "[0:a][1:a]amix=inputs=2:normalize=0", "-ac", String(channels), "-c:a", "pcm_f32le", source.path
                ])
                let original = try await samples(source)
                let output = try await ClipFilterRenderer.render(source: source, filters: [filter], audio: true, duration: 4)
                defer { try? FileManager.default.removeItem(at: output) }
                let reduced = try await samples(output)
                precondition(reduced.count == original.count && reduced.allSatisfy(\.isFinite))
                let reduction = 10 * log10(power(original, 0.3, 0.9) / power(reduced, 0.3, 0.9))
                precondition(reduction > 6, "Noise remained: \(reduction) dB")
                let voiceChange = 10 * log10(power(reduced, 1.5, 2.5) / power(original, 1.5, 2.5))
                precondition(voiceChange > -4, "Voiced section attenuated excessively: \(voiceChange)")
                print("PASS: amplitude \(amplitude), \(channels) channels, noise reduction \(reduction) dB, voiced-section level change \(voiceChange) dB; exact sample count")
                if amplitude == 0.05 && channels == 1 {
                    let manualOutput = try await ClipFilterRenderer.render(source: source, filters: [manual], audio: true, duration: 4)
                    defer { try? FileManager.default.removeItem(at: manualOutput) }
                    let manuallyReduced = try await samples(manualOutput)
                    precondition(power(manuallyReduced, 0.3, 0.9) < power(original, 0.3, 0.9) * 0.2)
                    var disabled = filter; disabled.enabled = false
                    let bypass = try await ClipFilterRenderer.render(source: source, filters: [disabled], audio: true, duration: 4)
                    defer { if bypass != source { try? FileManager.default.removeItem(at: bypass) } }
                    let bypassSamples = try await samples(bypass)
                    precondition(zip(original, bypassSamples).allSatisfy { abs($0 - $1) < 1e-5 })
                    let segment = SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: ProjectTime(seconds: 4)))
                    let record = MediaAssetRecord(name: "Spoken recording with room noise", originalPath: source.path,
                        duration: ProjectTime(seconds: 4), hasAudio: true, sourceEdit: [segment])
                    var project = TrimatoProject()
                    _ = project.putRecording(record, at: .zero)
                    let trackID = project.tracks.first(where: { $0.kind == .audio })!.id
                    try project.setTrackEffects(trackID: trackID, filters: [filter], applying: [.backgroundNoise])
                    let restoredProject = try JSONDecoder().decode(TrimatoProject.self, from: JSONEncoder().encode(project))
                    let previewProject = try restoredProject.cuttingBoardPreview(trackID: trackID)
                    for (name, selected) in [("track preview", previewProject), ("project export", restoredProject)] {
                        let result = try await ProjectCompositionBuilder.build(project: selected, mediaURLs: [record.id: source],
                            purpose: name == "track preview" ? .preview : .finalExport)
                        defer { for url in result.temporaryMediaURLs { try? FileManager.default.removeItem(at: url) } }
                        let destination = directory.appendingPathComponent(name + ".wav")
                        try await AudioOnlyExporter.export(asset: result.playbackAsset, audioMix: result.audioMix,
                            timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 4, preferredTimescale: 48000)),
                            format: .wav24, to: destination, progress: { _ in })
                        let actual = try await samples(destination)
                        precondition(actual.count == reduced.count)
                        let error = zip(actual, reduced).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(actual.count)
                        precondition(error < 1e-8, "\(name) disagreed with clip processing: \(error)")
                        print("PASS: \(name) matches processed clip after saving/restoring track effect")
                    }
                }
            }
        }
        let silent = directory.appendingPathComponent("silence.wav")
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo", "-t", "0.1", silent.path])
        let silentResult = try await ClipFilterRenderer.render(source: silent, filters: [filter], audio: true, duration: 0.1)
        defer { try? FileManager.default.removeItem(at: silentResult) }
        let silentSamples = try await samples(silentResult)
        precondition(silentSamples.allSatisfy { $0 == 0 })
        let cancelled = Task { try await ClipFilterRenderer.render(source: silent, filters: [filter], audio: true, duration: 0.1) }
        cancelled.cancel()
        do { _ = try await cancelled.value; fatalError("Cancelled render completed") } catch is CancellationError { }
        precondition(NSApp == nil)
        print("PASS: saved settings, manual adjustment, bypass, short 44.1 kHz stereo silence, cancellation. No application or audio playback.")
    }
}
