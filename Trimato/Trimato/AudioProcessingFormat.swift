import AVFoundation
import Foundation

/// Clip processing keeps its source rate. A mixed project uses the highest source
/// rate once, avoiding repeated reductions between filters, transitions and export.
nonisolated struct AudioProcessingFormat: Equatable, Sendable {
    let sampleRate: Double
    let channels: Int

    static func select(_ sources: [AudioProcessingFormat], stereoMix: Bool = false) throws -> Self {
        guard sources.allSatisfy({ $0.sampleRate.isFinite && $0.sampleRate > 0 && (1...2).contains($0.channels) }) else {
            throw AudioProcessingError.unsupportedFormat
        }
        return Self(sampleRate: sources.map(\.sampleRate).max() ?? 48_000,
                    channels: stereoMix ? 2 : sources.map(\.channels).max() ?? 2)
    }

	// Equal rates and channel counts do not guarantee compatible PCM.
	// A camera's big-endian integer samples and the effect renderer's float
	// samples can cause a single composition track to stop at their join.
	enum PCMLayout: Hashable {
		case rendered
		case other(bits: UInt32, flags: UInt32)

		init?(_ description: CMFormatDescription) {
			guard let value = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
				value.mFormatID == kAudioFormatLinearPCM else { return nil }
			let flags = value.mFormatFlags
			if value.mBitsPerChannel == 32, flags & kAudioFormatFlagIsFloat != 0,
				flags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0 {
				self = .rendered
			} else {
				self = .other(bits: value.mBitsPerChannel, flags: flags)
			}
		}
	}

    static func inspect(tracks: [AVAssetTrack], stereoMix: Bool) async throws -> Self {
        var formats: [Self] = []
        for track in tracks {
            for description in try await track.load(.formatDescriptions) {
                if let value = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                    formats.append(Self(sampleRate: value.mSampleRate, channels: Int(value.mChannelsPerFrame)))
                }
            }
        }
        return try select(formats, stereoMix: stereoMix)
    }

	// Keep alternate representations out of stereo edits. A format with
	// only one nonstandard stream can still use FFmpeg's decoder.
	static func editingIndex(in streams: [FFmpegMediaProbe.Report.Stream]) -> Int {
		streams.firstIndex {
			(1...2).contains($0.channels ?? 0) && $0.codecTag != "apac" && $0.codecName != "apac"
		} ?? 0
	}

	/// Fill only missing time before cutting. Resetting the first available
	/// sample to zero first would move every later cue earlier in the edit.
	// Ignore millisecond timestamp rounding, but preserve smaller gaps than
	// the resampler's default 100 ms threshold.
	static let alignment = "async=1:first_pts=0:min_hard_comp=0.002"
	static let alignedInput = "aresample=" + alignment

	static func window(start: Double, length: Double, rate: Int) -> String {
		let first = Int64((max(0, start) * Double(rate)).rounded())
		let count = max(1, Int64((length * Double(rate)).rounded()))
		return "apad=whole_len=\(first + count),atrim=start_sample=\(first):end_sample=\(first + count),asetpts=PTS-STARTPTS"
	}

    /// Select one compatible representation, never combine alternate AAC/APAC tracks.
    static func selectedTrack(in asset: AVAsset) async throws -> AVAssetTrack? {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        for track in tracks {
            let descriptions = try await track.load(.formatDescriptions)
            if !descriptions.isEmpty, descriptions.allSatisfy({ description in
                guard let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return false }
                return (1...2).contains(audio.mChannelsPerFrame) && audio.mFormatID != 0x61706163
            }) { return track }
        }
        if !tracks.isEmpty { throw AudioProcessingError.unsupportedFormat }
        return nil
    }

    static func exportTracks(in asset: AVAsset) async throws -> [AVAssetTrack] {
        if !(asset is AVComposition) {
            return try await selectedTrack(in: asset).map { [$0] } ?? []
        }
        var result: [AVAssetTrack] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            if try await !track.load(.formatDescriptions).isEmpty { result.append(track) }
        }
        return result
    }

	// Convert only at the encoder boundary. The reader and writer must agree
	// on the rate so a sample count still describes the same span of time.
	func forAAC() throws -> Self {
		var codec = kAudioFormatMPEG4AAC
		let property = kAudioFormatProperty_AvailableEncodeSampleRates
		let specifierSize = UInt32(MemoryLayout.size(ofValue: codec))
		var size: UInt32 = 0
		guard AudioFormatGetPropertyInfo(property, specifierSize, &codec, &size) == noErr,
			size > 0, Int(size).isMultiple(of: MemoryLayout<AudioValueRange>.stride) else {
			throw ExportFailure.cannotEncode
		}
		var ranges = Array(repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.stride)
		let status = ranges.withUnsafeMutableBytes { bytes in
			AudioFormatGetProperty(property, specifierSize, &codec, &size, bytes.baseAddress)
		}
		guard status == noErr else { throw ExportFailure.cannotEncode }
		for rate in [sampleRate, 48_000, 44_100] where ranges.contains(where: { $0.mMinimum <= rate && rate <= $0.mMaximum }) {
			if rate != sampleRate { ExportReport.current?.event("AAC conversion from=\(sampleRate) to=\(rate)") }
			return Self(sampleRate: rate, channels: channels)
		}
		throw ExportFailure.cannotEncode
	}

	var aacBitRate: Int {
		let target = min(160_000, Int(sampleRate * 3.5)) * channels
		// AVAssetWriter can accept settings above the converter's limit
		// and fail only when the first samples arrive.
		let rates = AudioExportCapabilities.bitrates(Int(sampleRate.rounded()), channels)
		guard let ceiling = rates.last else { return target }
		return min(target, ceiling * 1_000)
	}

    var floatPCMSettings: [String: Any] { pcmSettings(bitDepth: 32, floatingPoint: true) }

    func pcmSettings(bitDepth: Int, floatingPoint: Bool = false) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM,
         AVSampleRateKey: sampleRate,
         AVNumberOfChannelsKey: channels,
         AVLinearPCMBitDepthKey: bitDepth,
         AVLinearPCMIsFloatKey: floatingPoint,
         AVLinearPCMIsBigEndianKey: false,
         AVLinearPCMIsNonInterleaved: false]
    }
}

nonisolated enum AudioProcessingError: LocalizedError {
    case unsupportedFormat

    var errorDescription: String? {
        "Trimato's mixer supports mono and stereo audio. This source's audio format cannot be mixed without changing its channels or sample rate. The audio has not been downmixed."
    }
}
