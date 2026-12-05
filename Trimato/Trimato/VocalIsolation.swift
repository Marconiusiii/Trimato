import CryptoKit
import Foundation

nonisolated enum VocalIsolation {
    static let modelSHA256 = "6b8943dc4a9b6b24425873992a44f29c0577503276456af46a8854774faeb294"
    static let cacheIdentity = "rnnoise-v1-" + modelSHA256

    static func modelURL(bundle: Bundle = .main) throws -> URL {
        guard let url = bundle.url(forResource: "rnnoise-std", withExtension: "rnnn")
            ?? bundle.url(forResource: "rnnoise-std", withExtension: "rnnn", subdirectory: "Models"),
              let data = try? Data(contentsOf: url),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == modelSHA256 else {
            throw MediaSourceError.unreadable("Vocal Isolation could not load its bundled speech model. Reinstall Trimato to restore the model.")
        }
        return url
    }

    static func graph(filter: ClipFilter, sampleRate: Int, bundle: Bundle = .main) throws -> String {
        try filter.validate()
        guard filter.value("mix") > 0 else { return "anull" }
        let model = try modelURL(bundle: bundle)
        return processingGraph(filter: filter, sampleRate: sampleRate, model: model)
    }

    static func processingGraph(filter: ClipFilter, sampleRate: Int, model: URL) -> String {
        let key = "vi" + filter.id.uuidString.replacingOccurrences(of: "-", with: "")
        let mix = filter.value("mix") / 100
        // Keep a dry branch as the exact duration reference. RNNoise works at
        // 48 kHz in 480-sample blocks and delays the signal by one block.
        // Flush its final block, remove that delay, then restore the source rate.
        // amix duration=first discards padded samples at the dry branch's end.
        return "asplit=2[\(key)d][\(key)w];"
            + "[\(key)w]aresample=48000,apad=pad_len=960,"
            + "arnndn=m=\(escapedModelPath(model.path)):mix=1,"
            + "atrim=start_sample=480,asetpts=PTS-0.01/TB,aresample=\(sampleRate)[\(key)p];"
            + "[\(key)d][\(key)p]amix=inputs=2:duration=first:normalize=0:weights='\(1 - mix) \(mix)'"
    }

    static func escapedModelPath(_ path: String) -> String {
        // FFmpeg parses option values and then filtergraph syntax separately.
        // Escape both layers; Process arguments never go through a shell.
        func escape(_ text: String, characters: String) -> String {
            text.map { characters.contains($0) ? "\\" + String($0) : String($0) }.joined()
        }
        return escape(escape(path, characters: "\\': \t\n\r"), characters: "\\'[],; \t\n\r")
    }
}
