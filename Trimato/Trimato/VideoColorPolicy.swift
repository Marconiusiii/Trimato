import AVFoundation
import Foundation

nonisolated enum VideoColorPolicy: String, Sendable {
    case sdr, hlg

    static func resolve(asset: AVAsset, preserveHDR: Bool) async throws -> Self {
        guard preserveHDR else { return .sdr }
        for track in try await asset.loadTracks(withMediaType: .video) {
            if track.hasMediaCharacteristic(.containsHDRVideo) { return .hlg }
            for description in try await track.load(.formatDescriptions) {
                let transfer = CMFormatDescriptionGetExtension(description,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer == AVVideoTransferFunction_ITU_R_2100_HLG || transfer == AVVideoTransferFunction_SMPTE_ST_2084_PQ {
                    return .hlg
                }
            }
        }
        return .sdr
    }

    static func resolve(project: TrimatoProject, urls: [UUID: URL], preserveHDR: Bool) async throws -> Self {
        guard preserveHDR else { return .sdr }
        // Still images are rendered to SDR movies by StillImageRenderer, and
        // their URLs here point at the original JPEG/PNG, which AVFoundation
        // can't open as a movie. Probing them failed export preparation.
        let ids = Set(project.tracks.filter { $0.kind == .video }.flatMap(\.clips).map(\.assetID))
            .filter { project.asset(id: $0)?.image == nil }
        for id in ids {
            if let url = urls[id], try await resolve(asset: AVURLAsset(url: url), preserveHDR: true) == .hlg { return .hlg }
        }
        return .sdr
    }

    var properties: [String: String] {
        [AVVideoColorPrimariesKey: self == .hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
         AVVideoTransferFunctionKey: self == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
         AVVideoYCbCrMatrixKey: self == .hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2]
    }

    func apply(to composition: AVMutableVideoComposition) {
        composition.colorPrimaries = properties[AVVideoColorPrimariesKey]
        composition.colorTransferFunction = properties[AVVideoTransferFunctionKey]
        composition.colorYCbCrMatrix = properties[AVVideoYCbCrMatrixKey]
        // The HEVC writer regenerates metadata from the finished frames.
        composition.perFrameHDRDisplayMetadataPolicy = .propagate
    }

    func validate(format: ExportFormat) throws {
        if self == .hlg, !format.isAudioOnly, !format.supportsHDR {
            throw ProjectExporter.ExportError.encodingFailed(
                "The selected format cannot retain the video’s full brightness and color range. Choose another video format.")
        }
    }

    static func composition(for asset: AVAsset, policy: Self) async throws -> AVMutableVideoComposition {
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
		// A rotation matrix can put the displayed picture at a negative
		// origin. Normalize it before choosing the output dimensions.
		let tracks = try await asset.loadTracks(withMediaType: .video)
		if tracks.count == 1, let track = tracks.first {
			let transform = try await track.load(.preferredTransform)
			if !transform.isIdentity {
				let size = try await track.load(.naturalSize)
				let bounds = CGRect(origin: .zero, size: size).applying(transform)
				let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
				layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)), at: .zero)
				let instruction = AVMutableVideoCompositionInstruction()
				instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
				instruction.layerInstructions = [layer]
				composition.renderSize = bounds.size
				composition.instructions = [instruction]
			}
		}
		policy.apply(to: composition)
        return composition
    }
}
