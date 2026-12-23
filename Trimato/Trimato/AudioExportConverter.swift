import AVFoundation

// Keep stereo through mixer processing. The reader handles sample rate,
// then this final step changes only the channel layout of each PCM frame.
nonisolated struct AudioExportConverter: Sendable {
	let inputChannels: Int
	let output: AudioProcessingFormat

	func convert(_ source: CMSampleBuffer) throws -> CMSampleBuffer {
		guard inputChannels != output.channels else { return source }
		let frames = CMSampleBufferGetNumSamples(source)
		guard frames > 0, let data = CMSampleBufferGetDataBuffer(source),
			let description = CMSampleBufferGetFormatDescription(source),
			let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
			pcm.mFormatID == kAudioFormatLinearPCM, pcm.mFormatFlags & kAudioFormatFlagIsFloat != 0,
			pcm.mBitsPerChannel == 32, pcm.mChannelsPerFrame == inputChannels,
			pcm.mBytesPerFrame == inputChannels * 4, pcm.mSampleRate == output.sampleRate,
			CMBlockBufferGetDataLength(data) == frames * inputChannels * 4 else { throw ExportFailure.audioConfiguration }
		var values = [Float](repeating: 0, count: frames * inputChannels)
		let status = values.withUnsafeMutableBytes {
			CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
		}
		guard status == noErr else { throw ExportFailure.unreadable }
		let length = frames * output.channels * 4
		var block: CMBlockBuffer?
		guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
			blockLength: length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
			dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
			let block else { throw ExportFailure.cannotEncode }
		var address: UnsafeMutablePointer<Int8>?
		guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
			totalLengthOut: nil, dataPointerOut: &address) == noErr, let address else { throw ExportFailure.cannotEncode }
		let destination = UnsafeMutableRawPointer(address).bindMemory(to: Float.self, capacity: length / 4)
		for index in 0..<frames {
			let sample = inputChannels == 2 ? (values[2 * index] + values[2 * index + 1]) * 0.5 : values[index]
			guard sample.isFinite, abs(sample) <= 1 else { throw ExportFailure.tooLoud }
			destination[index * output.channels] = sample
			if output.channels == 2 { destination[index * 2 + 1] = sample }
		}
		guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: output.sampleRate,
			channels: AVAudioChannelCount(output.channels), interleaved: true) else { throw ExportFailure.audioConfiguration }
		var result: CMSampleBuffer?
		guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
			dataBuffer: block, formatDescription: format.formatDescription, sampleCount: frames,
			presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source), packetDescriptions: nil,
			sampleBufferOut: &result) == noErr, let result else { throw ExportFailure.cannotEncode }
		return result
	}
}
