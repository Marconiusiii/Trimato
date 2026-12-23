import AudioToolbox
import Foundation

nonisolated enum AudioExportCapabilities {
	static let rates = [22050, 32000, 44100, 48000]

	// Query the configured AAC-LC converter, not the codec-wide list.
	// Both exporters offer the same choices, including when a clip falls
	// back to native encoding for HDR or spatial source material.
	private static let supported: [Int: [Int]] = {
		var result = [Int: [Int]]()
		for hz in [8000, 11025, 12000, 16000, 24000] + rates {
			for channels in 1...2 {
				let count = UInt32(channels)
				var input = AudioStreamBasicDescription(mSampleRate: Double(hz), mFormatID: kAudioFormatLinearPCM,
					mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4 * count, mFramesPerPacket: 1,
					mBytesPerFrame: 4 * count, mChannelsPerFrame: count, mBitsPerChannel: 32, mReserved: 0)
				var output = AudioStreamBasicDescription(mSampleRate: Double(hz), mFormatID: kAudioFormatMPEG4AAC,
					mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
					mChannelsPerFrame: count, mBitsPerChannel: 0, mReserved: 0)
				var converter: AudioConverterRef?
				guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { continue }
				defer { AudioConverterDispose(converter) }
				let property = kAudioConverterApplicableEncodeBitRates
				var size: UInt32 = 0
				guard AudioConverterGetPropertyInfo(converter, property, &size, nil) == noErr, size > 0 else { continue }
				let stride = MemoryLayout<AudioValueRange>.stride
				var ranges = Array(repeating: AudioValueRange(), count: Int(size) / stride)
				let status = ranges.withUnsafeMutableBytes {
					AudioConverterGetProperty(converter, property, &size, $0.baseAddress!)
				}
				guard status == noErr else { continue }
				let available = ranges.prefix(Int(size) / stride)
				result[hz * 10 + channels] = (1...320).filter { kbps in
					let value = Double(kbps * 1000)
					return kbps * 1000 <= hz * 6 * channels && available.contains { $0.mMinimum <= value && value <= $0.mMaximum }
				}
			}
		}
		return result
	}()

	static func bitrates(_ rate: Int, _ channels: Int) -> [Int] {
		supported[rate * 10 + channels] ?? []
	}
}
