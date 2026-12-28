import AVFoundation
import os

/// A reader may remain inside copyNextSampleBuffer even after cancelReading.
/// Never keep a writer callback or a Swift task waiting on that call after
/// cancellation. Only the delivery queue calls next(), one sample at a time.
nonisolated final class ExportSampleReader: @unchecked Sendable {
	private let readQueue = DispatchQueue(label: "com.marconius.trimato.sample-read", qos: .userInitiated)
	private let condition = NSCondition()
	// The framework output is consumed exclusively on readQueue. Keep its
	// owner alive until a late framework callback actually returns.
	private let read: () -> CMSampleBuffer?
	private var cancelled = false
	private var pending = false
	private var sample: CMSampleBuffer?

	init(reader: AVAssetReader, output: AVAssetReaderOutput, startOnFirstRead: Bool = false) {
		var needsStart = startOnFirstRead
		read = { [reader, output] in
			if needsStart {
				needsStart = false
				guard reader.startReading() else { return nil }
			}
			return withExtendedLifetime(reader) { output.copyNextSampleBuffer() }
		}
	}

	init(read: @escaping @Sendable () -> CMSampleBuffer?) {
		self.read = read
	}

	enum ReadError: Error { case overdue }

	func next(timeout: TimeInterval? = nil) throws -> CMSampleBuffer? {
		condition.lock()
		defer { condition.unlock() }
		guard !cancelled else { return nil }
		pending = true
		readQueue.async { [self] in
			let result = read()
			condition.lock()
			if !cancelled { sample = result }
			pending = false
			condition.signal()
			condition.unlock()
		}
		let deadline = timeout.map { Date(timeIntervalSinceNow: $0) }
		while pending && !cancelled {
			if let deadline {
				if !condition.wait(until: deadline), pending, !cancelled {
					cancelled = true
					throw ReadError.overdue
				}
			} else {
				condition.wait()
			}
		}
		defer { sample = nil }
		return cancelled ? nil : sample
	}

	func cancel() {
		condition.lock()
		cancelled = true
		condition.signal()
		condition.unlock()
	}
}

/// Each input owns a separate reader. Cleanup runs once and does not require
/// the framework to finish cancelling before an export error can be shown.
nonisolated final class ExportReaderStop: @unchecked Sendable {
	private let reader: AVAssetReader
	private let requested = OSAllocatedUnfairLock(initialState: false)

	init(_ reader: AVAssetReader) { self.reader = reader }

	func request() {
		let first = requested.withLock { requested in
			guard !requested else { return false }
			requested = true
			return true
		}
		guard first else { return }
		DispatchQueue.global(qos: .userInitiated).async { [self] in
			if reader.status == .reading { reader.cancelReading() }
		}
	}
}

/// A blocked read must not block the other input or its own watchdog.
/// Only real media delivery resets the deadline, never the UI percentage.
nonisolated final class WriterReadiness: Sendable {
	private let waitingSince = OSAllocatedUnfairLock(initialState: Optional<SuspendingClock.Instant>.none)
	private let limit: Duration

	init(limit: Duration = .seconds(300)) { self.limit = limit }

	func advanced() { waitingSince.withLock { $0 = nil } }

	func check(now: SuspendingClock.Instant = .now) throws {
		let stalled = waitingSince.withLock { start in
			guard let start else {
				start = now
				return false
			}
			return now - start >= limit
		}
		if stalled {
			ExportReport.current?.event("Media delivery deadline reached")
			throw ExportFailure.stalled
		}
	}
}

/// Pull samples only when the native writer asks for them.
nonisolated final class AssetSamplePump: @unchecked Sendable {
	// Capture task-local context before AVFoundation switches to its delivery queue.
	private let report = ExportReport.current
	private let isVideo: Bool
	private var readerStop: ExportReaderStop
	private let activeRead: OSAllocatedUnfairLock<(ExportSampleReader, ExportReaderStop)>
	typealias Restart = (CMTime) throws -> (AVAssetReader, AVAssetReaderOutput)
	private var restart: Restart?
	private let readTimeout: TimeInterval
	private let frameDuration: CMTime
	private let fixedCadence: Bool
	private var currentPicture: CMSampleBuffer?
	private var followingPicture: CMSampleBuffer?
	private var frameIndex: Int64 = 0
	private let movieEnd: CMTime?
	private let conversion: AudioExportConverter?
	private var audioCoverage: ExportOutputValidator.AudioCoverage?
	private var nextFrame: CMTime?
	private let readiness: WriterReadiness
	private let queue: DispatchQueue
    private let cancellation = OSAllocatedUnfairLock(initialState: false)
	private var reader: AVAssetReader
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
	private var samples: ExportSampleReader
    private let sessionStart: CMTime
    private let duration: Double
    private let progress: (@MainActor @Sendable (Double) -> Void)?
    // The queue exclusively owns the following state.
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false
    private var monitor: DispatchSourceTimer?
    private let progressClosed = OSAllocatedUnfairLock(initialState: false)
    private var lastProgress = ContinuousClock.now - .seconds(1)

    init(reader: AVAssetReader, writer: AVAssetWriter, input: AVAssetWriterInput,
		 samples: ExportSampleReader, start: CMTime, duration: Double,
         progress: (@MainActor @Sendable (Double) -> Void)? = nil,
		 readerStop: ExportReaderStop, readiness: WriterReadiness,
		 movieEnd: CMTime? = nil, audioCoverage: ExportOutputValidator.AudioCoverage? = nil, conversion: AudioExportConverter? = nil,
		 readTimeout: TimeInterval = 30, frameDuration: CMTime = .invalid, fixedCadence: Bool = false, restart: Restart? = nil) {
		self.movieEnd = movieEnd
		self.audioCoverage = audioCoverage
		self.conversion = conversion
		self.fixedCadence = fixedCadence
		self.frameDuration = frameDuration
		self.restart = restart
		self.readTimeout = readTimeout
		activeRead = OSAllocatedUnfairLock(initialState: (samples, readerStop))
		self.readerStop = readerStop
		isVideo = input.mediaType == .video
		queue = DispatchQueue(label: isVideo ? "com.marconius.trimato.export-video" : "com.marconius.trimato.export-audio", qos: .userInitiated)
		self.readiness = readiness
		self.reader = reader
		self.writer = writer
		self.input = input
		self.samples = samples
        self.sessionStart = start; self.duration = duration; self.progress = progress
    }

    @concurrent
    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !self.cancelled else { continuation.resume(throwing: CancellationError()); return }
                    self.continuation = continuation
                    let monitor = DispatchSource.makeTimerSource(queue: self.queue)
                    monitor.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
                    monitor.setEventHandler { [weak self] in self?.checkFailure() }
                    self.monitor = monitor
                    monitor.resume()
                    self.input.requestMediaDataWhenReady(on: self.queue) { [weak self] in self?.appendAvailable() }
                }
            }
        } onCancel: {
            self.cancellation.withLock { $0 = true }
			let (samples, stop) = self.activeRead.withLock { $0 }
			samples.cancel()
			stop.request()
			self.queue.async {
				self.cancelled = true
				self.finish(.failure(CancellationError()))
			}
		}
	}

	// Only retry a single stuck video read. Keep the same writer and audio
	// stream, and require the replacement to begin at the exact frame boundary.
	private func readSample() throws -> CMSampleBuffer? {
		let sample = try readWithRecovery()
		// Fixed cadence reads one picture ahead. Resume after the last
		// picture read, even when the writer has repeated an earlier picture.
		if restart != nil, let sample {
			let end = sample.presentationTimeStamp + frameDuration
			nextFrame = frameDuration.isNumeric && frameDuration > .zero && end < reader.timeRange.end ? end : nil
		}
		return sample
	}

	private func readWithRecovery() throws -> CMSampleBuffer? {
		guard let restart, let nextFrame else { return try samples.next() }
		do {
			return try samples.next(timeout: readTimeout)
		} catch ExportSampleReader.ReadError.overdue {
			self.restart = nil
			readerStop.request()
			guard !cancellation.withLock({ $0 }) else { throw CancellationError() }
			report?.event("Restarting video read at seconds=\(nextFrame.seconds)")
			let (replacement, output) = try restart(nextFrame)
			reader = replacement
			readerStop = ExportReaderStop(replacement)
			samples = ExportSampleReader(reader: replacement, output: output, startOnFirstRead: true)
			activeRead.withLock { $0 = (samples, readerStop) }
			guard !cancellation.withLock({ $0 }) else { throw CancellationError() }
			let first = try samples.next()
			guard !cancellation.withLock({ $0 }) else { throw CancellationError() }
			guard let first, CMSampleBufferGetPresentationTimeStamp(first) == nextFrame else {
				report?.event("Video restart could not confirm next frame")
				throw replacement.error ?? ExportFailure.stalled
			}
			report?.event("Video resumed at expected frame")
			return first
		}
	}

	// The movie mixer supplies interleaved PCM. A final buffer may straddle
	// the selected out point even when its start time is inside the range.
	static func boundedAudio(_ sample: CMSampleBuffer, end: CMTime) throws -> CMSampleBuffer? {
		let start = CMSampleBufferGetPresentationTimeStamp(sample)
		guard start.isNumeric, end.isNumeric else { throw ExportFailure.verification }
		guard start < end else { return nil }
		let duration = CMSampleBufferGetDuration(sample)
		if duration.isNumeric, duration > .zero, start + duration <= end { return sample }
		guard let format = CMSampleBufferGetFormatDescription(sample),
			let audio = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
			audio.mFormatID == kAudioFormatLinearPCM, audio.mSampleRate > 0,
			audio.mSampleRate <= Double(Int32.max), audio.mSampleRate.rounded() == audio.mSampleRate else {
			throw ExportFailure.cannotEncode
		}
		let frames = (end - start).convertScale(Int32(audio.mSampleRate), method: .roundTowardPositiveInfinity).value
		guard frames > 0 else { return nil }
		guard frames < CMSampleBufferGetNumSamples(sample) else { return sample }
		var clipped: CMSampleBuffer?
		guard CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: sample,
			sampleRange: CFRange(location: 0, length: Int(frames)), sampleBufferOut: &clipped) == noErr,
			let clipped else { throw ExportFailure.cannotEncode }
		return clipped
	}

	// The native compositor can coalesce identical frames. Hold at most
	// two pictures and sample them on the requested presentation clock.
	private func outputSample() throws -> CMSampleBuffer? {
		guard fixedCadence else { return try readSample() }
		let offset = CMTime(value: frameDuration.value * frameIndex, timescale: frameDuration.timescale)
		guard offset.seconds < duration - 0.0000001 else { return nil }
		let time = sessionStart + offset
		if currentPicture == nil {
			currentPicture = try readSample()
			followingPicture = try readSample()
		}
		while let next = followingPicture, next.presentationTimeStamp <= time {
			currentPicture = next
			followingPicture = try readSample()
		}
		guard let picture = currentPicture else { throw ExportFailure.shortPicture }
		if followingPicture == nil, !picture.duration.isNumeric, time.seconds - picture.presentationTimeStamp.seconds > max(0.15, 2 * frameDuration.seconds) {
			throw ExportFailure.shortPicture
		}
		if followingPicture == nil, picture.duration.isNumeric,
			time >= picture.presentationTimeStamp + picture.duration + frameDuration {
			throw ExportFailure.shortPicture
		}
		var timing = CMSampleTimingInfo(duration: frameDuration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
		var copy: CMSampleBuffer?
		guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: picture,
			sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
			let copy else { throw ExportFailure.videoConfiguration }
		frameIndex += 1
		return copy
	}

	private func appendAvailable() {
        guard continuation != nil else { return }
        while input.isReadyForMoreMediaData {
            if cancellation.withLock({ $0 }) {
                cancelled = true
                finish(.failure(CancellationError()))
                return
            }
            guard !cancelled, writer.status == .writing, reader.status != .failed else { checkFailure(); return }
			report?.input(video: isVideo, state: "reading")
			let result: CMSampleBuffer?
			do {
				if let original = try outputSample() {
					let raw = try conversion?.convert(original) ?? original
					if let movieEnd, !isVideo {
						result = try Self.boundedAudio(raw, end: movieEnd)
						if CMSampleBufferGetNumSamples(raw) != (result.map(CMSampleBufferGetNumSamples) ?? 0) {
							report?.event("Final audio frames supplied=\(CMSampleBufferGetNumSamples(raw)) used=\(result.map(CMSampleBufferGetNumSamples) ?? 0)")
						}
					} else {
						result = raw
					}
				} else {
					result = nil
				}
			} catch { finish(.failure(error)); return }
			guard let sample = result else {
				if cancellation.withLock({ $0 }) || reader.status == .cancelled {
					finish(.failure(CancellationError()))
					return
				}
				if reader.status == .failed || writer.status != .writing { checkFailure(); return }
				if let coverage = audioCoverage {
					report?.audioCoverage(coverage, status: reader.status)
					do { try audioCoverage?.finish() }
					catch { finish(.failure(error)); return }
				}
				readiness.advanced()
				report?.input(video: isVideo, state: "finishing")
                input.markAsFinished()
				report?.input(video: isVideo, state: "finished")
                finish(.success(()))
                return
            }
			report?.input(video: isVideo, state: "appending")
			guard !cancellation.withLock({ $0 }) else { finish(.failure(CancellationError())); return }
			do { try audioCoverage?.accept(sample) }
			catch {
				if let coverage = audioCoverage { report?.audioCoverage(coverage, status: reader.status) }
				finish(.failure(error))
				return
			}
            guard input.append(sample) else { checkFailure(force: true); return }
			readiness.advanced()
			report?.input(video: isVideo, state: "waiting", seconds: CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            if let progress, lastProgress.duration(to: .now) >= .milliseconds(200) {
                lastProgress = .now
                let elapsed = (CMSampleBufferGetPresentationTimeStamp(sample) - sessionStart).seconds
                let value = min(max(elapsed / duration, 0), 0.99)
                let closed = progressClosed
                Task { @MainActor in
                    guard !closed.withLock({ $0 }) else { return }
                    progress(value)
                }
            }
        }
    }

    private func checkFailure(force: Bool = false) {
        if cancelled || cancellation.withLock({ $0 }) || reader.status == .cancelled || writer.status == .cancelled {
            finish(.failure(CancellationError()))
        } else if force || reader.status == .failed || writer.status != .writing {
			let error = writer.error ?? reader.error ?? (reader.status == .failed ? ExportFailure.unreadable : .cannotEncode)
			finish(.failure(error))
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        progressClosed.withLock { $0 = true }
        monitor?.cancel(); monitor = nil
		if case .failure = result { readerStop.request() }
		continuation.resume(with: result)
    }
}

extension AssetSamplePump {
	// Propagate the first input error immediately so the group cancels its peer.
	static func deliver(_ primary: @escaping @Sendable () async throws -> Void,
						audio: (@Sendable () async throws -> Void)?, readiness: WriterReadiness) async throws {
		try await withThrowingTaskGroup(of: Void.self) { group in
			group.addTask { try await primary() }
			if let audio { group.addTask { try await audio() } }
			group.addTask {
				while true {
					try await Task.sleep(for: .seconds(1), clock: .suspending)
					try readiness.check()
				}
			}
			defer { group.cancelAll() }
			// Only the media tasks can return normally. Once both have ended
			// the watchdog must stop before finalization begins.
			for _ in 0..<(audio == nil ? 1 : 2) {
				_ = try await group.next()
			}
		}
	}
}

/// Serialize the start of finalization with cancellation. AVFoundation invokes
/// its completion handler on cancellation too, so keep staged files until then.
nonisolated final class WriterFinalization: @unchecked Sendable {
	private let writer: AVAssetWriter
	private let queue = DispatchQueue(label: "com.marconius.trimato.finish-writer")
	private var started = false
	private var cancelled = false

	init(_ writer: AVAssetWriter) { self.writer = writer }

	func finish(at end: CMTime? = nil) async throws {
		try Task.checkCancellation()
		await withTaskCancellationHandler {
			await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
				queue.async { [self] in
					guard !cancelled, writer.status == .writing else {
						continuation.resume()
						return
					}
					if let end { writer.endSession(atSourceTime: end) }
					started = true
					writer.finishWriting { continuation.resume() }
				}
			}
		} onCancel: {
			self.queue.async {
				self.cancelled = true
				if self.started && self.writer.status == .writing { self.writer.cancelWriting() }
			}
		}
		try Task.checkCancellation()
	}
}

/// AVAssetExportSession exposes overall progress, not individual frame times.
/// A flat percentage alone does not mean the movie has stopped growing.
nonisolated struct NativeExportActivity {
	private var lastChange: SuspendingClock.Instant?
	private var progress: Float?
	private var status: AVAssetExportSession.Status?
	private var bytes: ExportFileObservation.Sizes?
	let limit: Duration

	mutating func stalled(progress: Float, status: AVAssetExportSession.Status, bytes: ExportFileObservation.Sizes?,
						  now: SuspendingClock.Instant = .now) -> Bool {
		if self.progress != progress || self.status != status || (bytes != nil && self.bytes != bytes) {
			self.progress = progress
			self.status = status
			if let bytes { self.bytes = bytes }
			lastChange = now
		}
		switch status {
		case .completed, .failed, .cancelled: return false
		default: return now - (lastChange ?? now) >= limit
		}
	}
}

/// Keep filesystem access off the cancellation and timeout paths. A slow
/// destination can hold up one stat call, never a queue of pending requests.
nonisolated final class ExportFileObservation: Sendable {
	struct Sizes: Sendable, Equatable {
		let output: Int64
		let scratch: Int64
	}

	private let size = OSAllocatedUnfairLock(initialState: Optional<Sizes>.none)
	var bytes: Sizes? { size.withLock { $0 } }

	func start(_ url: URL, scratch: URL?) -> DispatchSourceTimer {
		let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.marconius.trimato.export-size", qos: .utility))
		timer.setEventHandler { [weak self] in
			let manager = FileManager.default
			func length(_ file: URL) -> Int64 {
				let attributes = try? manager.attributesOfItem(atPath: file.path)
				return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
			}
			var working: Int64 = 0
			if let scratch, let contents = manager.enumerator(at: scratch, includingPropertiesForKeys: [.isRegularFileKey]) {
				for case let item as URL in contents {
					if (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
						working += length(item)
					}
				}
			}
			let result = Sizes(output: length(url), scratch: working)
			self?.size.withLock { $0 = result }
		}
		timer.schedule(deadline: .now(), repeating: .seconds(2))
		timer.resume()
		return timer
	}
}
