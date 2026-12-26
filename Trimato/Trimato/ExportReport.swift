import Foundation
import AVFoundation
import Darwin
import os

/// Only aggregate metrics and fixed stage names cross into this report. Never
/// serialize a project, a URL, a localized error or an encoder command line.
nonisolated final class ExportReport: @unchecked Sendable {
	@TaskLocal static var current: ExportReport?
	private static let latestID = OSAllocatedUnfairLock(initialState: Optional<UUID>.none)
	private let id = UUID()
	var isLatest: Bool { Self.latestID.withLock { $0 == id } }
	private static let queue = DispatchQueue(label: "com.marconius.trimato.export-report", qos: .utility)
	// Confined to queue. An older export must not overwrite a newer report.
	private nonisolated(unsafe) static var latest: ExportReport?
	private static var location: URL {
		URL.applicationSupportDirectory.appending(path: "Trimato/LatestExport.txt")
	}

	private struct Stream {
		var state: StaticString = "unobserved"
		var seconds: Double?
		var count = 0
		var summary: String {
			guard let seconds else { return state.description }
			return "\(state) pts=\(seconds) samples=\(count)"
		}
	}

	private struct Metrics {
		var stage = "Preparing export"
		var progress = 0.0
		var preparation = 0.0
		var session: Float?
		var sessionState: String?
		var outputBytes: ExportFileObservation.Sizes?
		var video = Stream()
		var audio = Stream()
		var changed = ContinuousClock.now
		var mainResponse = ContinuousClock.now
		var pingPending = false
	}
	private let metrics = OSAllocatedUnfairLock(initialState: Metrics())
	private let start = ContinuousClock.now
	private let file: URL
	// Only accessed on queue after initialization.
	private let header: String
	private var events = [String]()
	private var samples = [String]()
	private var timer: DispatchSourceTimer?
	private var status = "No final result recorded"
	private var storage = "Checking"
	private var lastData: Data?
	private var quiet = false

	init(project: TrimatoProject, format: ExportFormat, audio: ExportAudioMode,
		 range: ProjectTimeRange?, destination: URL, captions: CaptionDelivery,
		 descriptions: Bool, chapters: Bool, web: Bool = false, file: URL? = nil) {
		self.file = file ?? Self.location
		let info = ProcessInfo.processInfo
		let bundle = Bundle.main
		let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
		let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
		let tracks = TimelineTrackKind.allCases.map { kind in
			let group = project.tracks.filter { $0.kind == kind }
			return "\(kind.rawValue) tracks=\(group.count) clips=\(group.reduce(0) { $0 + $1.clips.count })"
		}
		let dimensions = project.format
		let sources = project.media
		let effects = project.tracks.filter { $0.kind == .audio }.flatMap(\.clips).flatMap(\.filters)
			.filter { $0.enabled && $0.kind.isAudio }.map { $0.kind.rawValue }
		header = """
		Trimato \(version) (\(build)) project export
		\(info.operatingSystemVersionString), \(Self.model()), CPUs=\(info.processorCount), RAM MiB=\(info.physicalMemory >> 20)
		Project seconds=\(project.duration.seconds) range start=\(range?.start.seconds ?? 0) duration=\(range?.duration.seconds ?? project.duration.seconds)
		Canvas=\(dimensions.width ?? 0)x\(dimensions.height ?? 0) fps=\(dimensions.frameRate ?? 0) transitions=\(project.transitions.count)
		\(tracks.joined(separator: "\n"))
		Audio effects=\(Set(effects).sorted().joined(separator: ",")) instances=\(effects.count)
		Sources=\(sources.count) with audio=\(sources.filter(\.hasAudio).count) with picture=\(sources.filter(\.hasVideo).count) images=\(sources.filter { $0.image != nil }.count) generators=\(sources.filter { $0.generator != nil }.count)
		Format=\(format.rawValue) audio=\(audio.rawValue) web=\(web) captions=\(captions.rawValue) descriptions=\(descriptions) chapters=\(chapters)
		"""
		Self.latestID.withLock { $0 = id }
		Self.queue.async { [self] in
			guard isLatest else { return }
			Self.latest?.timer?.cancel()
			Self.latest = self
			let timer = DispatchSource.makeTimerSource(queue: Self.queue)
			self.timer = timer
			timer.schedule(deadline: .now(), repeating: .seconds(5), leeway: .milliseconds(300))
			timer.setEventHandler { [weak self] in self?.poll() }
			timer.resume()
			persist()
		}
		// A slow external disk must not block the watchdog.
		DispatchQueue.global(qos: .utility).async { [weak self] in
			let folder = web ? destination : destination.deletingLastPathComponent()
			let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
			Self.queue.async { [weak self] in
				self?.storage = free.map { String($0 >> 20) } ?? "Unavailable"
			}
		}
	}

	private static func model() -> String {
		var bytes = [CChar](repeating: 0, count: 128)
		var count = bytes.count
		guard sysctlbyname("hw.model", &bytes, &count, nil, 0) == 0 else { return "Mac" }
		return String(cString: bytes)
	}

	private static func memory() -> String {
		var usage = rusage_info_v2()
		let result = withUnsafeMutablePointer(to: &usage) {
			$0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
				proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
			}
		}
		return result == 0 ? String(usage.ri_phys_footprint >> 20) : "unavailable"
	}

	func stage(_ name: StaticString) {
		metrics.withLock {
			$0.stage = name.description
			$0.session = nil
			$0.sessionState = nil
			$0.outputBytes = nil
			$0.changed = .now
		}
		event(name.description)
	}

	func event(_ text: String) {
		let time = start.duration(to: .now).components.seconds
		Self.queue.async { [self] in
			guard timer != nil else { return }
			events.append("+\(time)s \(text)")
			persist()
		}
	}

	func nativeSample(progress: Float, state: AVAssetExportSession.Status, bytes: ExportFileObservation.Sizes?) {
		let name: String
		switch state {
		case .unknown: name = "starting"
		case .waiting: name = "waiting"
		case .exporting: name = "exporting"
		case .completed: name = "completed"
		case .failed: name = "failed"
		case .cancelled: name = "cancelled"
		@unknown default: name = "unknown"
		}
		metrics.withLock {
			if $0.session != progress || $0.sessionState != name || (bytes != nil && $0.outputBytes != bytes) {
				$0.changed = .now
			}
			$0.session = progress
			$0.sessionState = name
			if let bytes { $0.outputBytes = bytes }
		}
	}

	// AVAssetExportSession exposes overall progress, not per-input timestamps.
	// Sample off the main actor and away from the report's persistence queue.
	func observe(_ session: AVAssetExportSession) -> Task<Void, Never> {
		Task.detached(priority: .utility) { [weak self] in
			while !Task.isCancelled {
				let value = session.progress
				guard !Task.isCancelled else { return }
				self?.nativeSample(progress: value, state: session.status, bytes: nil)
				try? await Task.sleep(for: .seconds(2))
			}
		}
	}

	func preparation(_ value: Double) {
		metrics.withLock {
			if $0.preparation != value { $0.changed = .now }
			$0.preparation = value
		}
	}

	func progress(_ value: Double) {
		guard value.isFinite else { return }
		metrics.withLock {
			if $0.progress != value { $0.changed = .now }
			$0.progress = value
		}
	}

	func input(video: Bool, state: StaticString, seconds: Double? = nil) {
		metrics.withLock { metrics in
			let key = video ? \Metrics.video : \Metrics.audio
			metrics[keyPath: key].state = state
			if let seconds {
				metrics[keyPath: key].seconds = seconds
				metrics[keyPath: key].count += 1
				metrics.changed = .now
			}
		}
	}

	// Use numeric media subtypes. Source names and metadata strings are private.
	func source(_ asset: AVURLAsset, track: AVAssetTrack, format: AudioProcessingFormat) async {
		var details = "Source audio rate=\(format.sampleRate) channels=\(format.channels)"
		if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
			details += " streams=\(tracks.count)"
		}
		if let description = try? await track.load(.formatDescriptions).first {
			details += " audio subtype=\(CMFormatDescriptionGetMediaSubType(description))"
		}
		if let range = try? await track.load(.timeRange) {
			details += " start=\(range.start.seconds) duration=\(range.duration.seconds)"
		}
		if let video = try? await asset.loadTracks(withMediaType: .video).first,
			let range = try? await video.load(.timeRange) {
			details += " video start=\(range.start.seconds) duration=\(range.duration.seconds)"
			if let description = try? await video.load(.formatDescriptions).first {
				details += " video subtype=\(CMFormatDescriptionGetMediaSubType(description))"
			}
			if let fps = try? await video.load(.nominalFrameRate) { details += " fps=\(fps)" }
		}
		event(details)
	}

	func audioCoverage(_ coverage: ExportOutputValidator.AudioCoverage, status: AVAssetReader.Status) {
		let expected = coverage.expectedEnd.map { String($0.seconds) } ?? "empty"
		event("PCM reader status=\(status.rawValue) frames=\(coverage.frames) through=\(coverage.through.seconds) expected end=\(expected)")
	}

	func verification(container: Double, expected: Double, picture: Double?, sound: Double?,
					  expectedPicture: Double?, expectedSound: Double?) {
		func timing(_ value: Double?) -> String { value.map { String($0) } ?? "unknown" }
		event("Checking duration seconds=\(container) expected=\(expected) video end=\(timing(picture)) expected=\(timing(expectedPicture)) audio end=\(timing(sound)) expected=\(timing(expectedSound))")
	}

	func failure(_ error: Error) {
		if let command = error as? FFmpegCommandError {
			event("Media tool \(command.tool.rawValue) exit=\(command.status)")
		}
		if let spatial = error as? SpatialAudioError, case .processingFailure(let step) = spatial {
			event("Spatial processing failed at step \(step)")
		}
		var next: NSError? = error as NSError
		for _ in 0..<4 {
			guard let e = next else { break }
			let known = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, "AVFoundationErrorDomain", NSURLErrorDomain]
			event("Error \(known.contains(e.domain) ? e.domain : "internal") code=\(e.code)")
			next = e.userInfo[NSUnderlyingErrorKey] as? NSError
		}
	}

	func finish(_ result: OperationProgressOutcome) {
		Self.queue.async { [self] in
			guard timer != nil else { return }
			timer?.cancel()
			timer = nil
			switch result {
			case .completed: status = "Completed"
			case .failed: status = "Failed"
			case .cancelled: status = "Cancelled"
			}
			persist()
		}
	}

	private func poll() {
		guard timer != nil else { return }
		let ping = metrics.withLock {
			if $0.pingPending { return false }
			$0.pingPending = true
			return true
		}
		if ping {
			DispatchQueue.main.async { [weak self] in
				self?.metrics.withLock {
					$0.mainResponse = .now
					$0.pingPending = false
				}
			}
		}
		persist()
	}

	private func persist() {
		guard Self.latest === self else { return }
		let m = metrics.withLock { $0 }
		let now = ContinuousClock.now
		let elapsed = start.duration(to: now).components.seconds
		let idle = m.changed.duration(to: now).components.seconds
		let main = m.mainResponse.duration(to: now).components.seconds
		if (idle >= 60) != quiet {
			quiet = idle >= 60
			events.append("+\(elapsed)s " + (quiet ? "No measured change for 60s" : "Measurements resumed"))
		}
		if events.count > 100 { events.removeFirst(events.count - 100) }
		let percent = String(format: "%.3f", m.progress * 100)
		let session = m.session.map { String(format: " native session=%.3f%%", $0 * 100) } ?? ""
		let sizes = m.outputBytes.map { " staged bytes=\($0.output) scratch bytes=\($0.scratch)" } ?? ""
		let state = m.sessionState.map { " state=\($0)\(sizes)" } ?? ""
		samples.append("+\(elapsed)s \(m.stage) \(percent)%\(session)\(state) preparation=\(m.preparation) unchanged=\(idle)s main response age=\(main)s memory MiB=\(Self.memory()) video=\(m.video.summary) audio=\(m.audio.summary)")
		if samples.count > 120 { samples.removeFirst() }
		let text = """
		\(header)
		Destination space available at start (MiB): \(storage)
		Result: \(status)

		Export events
		\(events.joined(separator: "\n"))

		Recent observations (input positions in seconds, where available)
		\(samples.joined(separator: "\n"))

		"""
		let data = Data(text.utf8)
		lastData = data
		do {
			try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
			try data.write(to: file, options: .atomic)
		} catch {
			// Keep the in-memory report available even on a full disk.
		}
	}

	// Read this job's result after the queued finish, even if the next job starts.
	func finalSnapshot() async -> Data? {
		await withCheckedContinuation { continuation in
			Self.queue.async { [self] in continuation.resume(returning: lastData) }
		}
	}

	// Queue the request before returning to the menu so a later export cannot
	// replace the requested report while the user chooses a destination.
	static func capture(file: URL? = nil, completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
		queue.async {
			if let latest, file == nil || file == latest.file {
				if latest.timer != nil { latest.persist() }
				completion(.success(latest.lastData))
				return
			}
			do { completion(.success(try Data(contentsOf: file ?? location))) }
			catch CocoaError.fileReadNoSuchFile { completion(.success(nil)) }
			catch { completion(.failure(error)) }
		}
	}

	static func snapshot(file: URL? = nil) async -> Data? {
		await withCheckedContinuation { continuation in
			capture(file: file) { result in continuation.resume(returning: try? result.get()) }
		}
	}
}
