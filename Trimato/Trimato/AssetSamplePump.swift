import AVFoundation
import os

/// The input tasks and cleanup share one reader. Stop it exactly once, even
/// when cancellation needs to interrupt a read on the delivery queue.
nonisolated final class ExportReaderStop: @unchecked Sendable {
	private let reader: AVAssetReader
	private let queue = DispatchQueue(label: "com.marconius.trimato.stop-reader")
	private var stopped = false

	init(_ reader: AVAssetReader) { self.reader = reader }

	private func stop() {
		guard !stopped else { return }
		stopped = true
		if reader.status == .reading { reader.cancelReading() }
	}

	func request() { queue.async { self.stop() } }
	func drain() { queue.sync { stop() } }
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
			throw ProjectExporter.ExportError.encodingFailed("Media processing stopped. Try exporting to a different drive or in a different format.")
		}
	}
}

/// Pull samples only when the native writer asks for them.
nonisolated final class AssetSamplePump: @unchecked Sendable {
	// Capture task-local context before AVFoundation switches to its delivery queue.
	private let report = ExportReport.current
	private let isVideo: Bool
	private let readerStop: ExportReaderStop
	private let readiness: WriterReadiness
	private let queue: DispatchQueue
    private let cancellation = OSAllocatedUnfairLock(initialState: false)
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let output: AVAssetReaderOutput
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
         output: AVAssetReaderOutput, start: CMTime, duration: Double,
         progress: (@MainActor @Sendable (Double) -> Void)? = nil,
		 readerStop: ExportReaderStop, readiness: WriterReadiness) {
		self.readerStop = readerStop
		isVideo = input.mediaType == .video
		queue = DispatchQueue(label: isVideo ? "com.marconius.trimato.export-video" : "com.marconius.trimato.export-audio", qos: .userInitiated)
		self.readiness = readiness
        self.reader = reader; self.writer = writer; self.input = input; self.output = output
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
			// A blocked sample read cannot service cancellation on its own queue.
			self.readerStop.request()
			self.queue.async {
				self.cancelled = true
				self.finish(.failure(CancellationError()))
			}
		}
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
            guard let sample = output.copyNextSampleBuffer() else {
				if cancellation.withLock({ $0 }) || reader.status == .cancelled {
					finish(.failure(CancellationError()))
					return
				}
				if reader.status == .failed || writer.status != .writing { checkFailure(); return }
				readiness.advanced()
				report?.input(video: isVideo, state: "finishing")
                input.markAsFinished()
				report?.input(video: isVideo, state: "finished")
                finish(.success(()))
                return
            }
			report?.input(video: isVideo, state: "appending")
			guard !cancellation.withLock({ $0 }) else { finish(.failure(CancellationError())); return }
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
			if let error = writer.error ?? reader.error { report?.failure(error) }
            let detail = (writer.error ?? reader.error).map { $0.localizedDescription }
                ?? "The media encoder stopped writing."
            finish(.failure(ProjectExporter.ExportError.encodingFailed(detail)))
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        progressClosed.withLock { $0 = true }
        monitor?.cancel(); monitor = nil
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

	func finish() async throws {
		try Task.checkCancellation()
		await withTaskCancellationHandler {
			await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
				queue.async { [self] in
					guard !cancelled, writer.status == .writing else {
						continuation.resume()
						return
					}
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
