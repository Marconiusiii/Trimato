import SwiftUI
import Combine
import AVFoundation

typealias ExportProgressHandler = @MainActor @Sendable (Double) -> Void

@MainActor
struct ExportJob {
	let name: String
	var directory = false
	var companion: ExportFailure.Companion?
	let render: (URL, @escaping ExportProgressHandler) async throws -> Void
}

@MainActor
final class ExporterSession: ObservableObject, Identifiable {
	static let sceneID = "exporter"
	static var windows: [UUID: ExporterSession] = [:]
	static var open: OpenWindowAction?
	enum Purpose: String {
		case project = "Export Project"
		case clip = "Export Clip"
		case web = "Export Web Video"
		case frame = "Export Frame"
		case waveform = "Export Waveform"
		case captions = "Export Captions"
		case transcript = "Export Description Transcript"
	}

	let id = UUID()
	weak var origin: NSWindow?
	let purpose: Purpose
	let project: TrimatoProject?
	let projectURL: URL?
	let urls: [UUID: URL]
	let model: ExportFormatSelectionModel
	let marked: ProjectTimeRange?
	let time: ProjectTime
	let kinds: [ExportKind]
	var valid: () -> Bool = { true }
	var available: () -> Bool = { true }
	var running: (Task<Void, Never>?) -> Void = { _ in }
	var clip: ((ExportSaveSelection, @escaping ExportProgressHandler) async throws -> Void)?
	var waveform: ((URL, WaveformImageFormat, WaveformImageOptions, @escaping ExportProgressHandler) async throws -> Void)?
	private var clipFormatChange: AnyCancellable?
	private let clipCaptions: [CaptionCue]
	var originalExtension = ""
	var additionalSources: [URL] = []
	var context: ExportFailure.Context = .project
	@Published var destination: ExportDestination
	@Published var name: String
	@Published var kind: ExportKind {
		didSet {
			model.audioOnly = kind == .audio
			if kind != .movie { model.audioMode = .highQualityStereo }
			else if model.offersAudioChoice && model.spatialUnavailableReason == nil { model.audioMode = .saved }
			if !canBurn && model.captionDelivery == .burnedIn { model.captionDelivery = .webVTT }
		}
	}
	@Published var delivery = TrackDelivery.full {
		didSet {
			if !canBurn && model.captionDelivery == .burnedIn { model.captionDelivery = .webVTT }
		}
	}
	@Published var chosen: Set<UUID>
	@Published var useMarks: Bool
	@Published var audioFormat = ExportFormat.m4a
	@Published var textFormat = ExportTextFormat.webVTT
	@Published var waveformFormat = WaveformImageFormat.svg
	@Published var waveformOptions = WaveformImageOptions()
	@Published var language = "en"
	@Published var issue: String? {
		didSet { if issue == nil { failureReport = nil } }
	}
	private(set) var failureReport: Data?
	@Published var conflicts: [String] = []
	@Published var progress = 0.0
	@Published var status = ""
	@Published var finished = false
	@Published private(set) var task: Task<Void, Never>?
	private var pending: (ExportFolderAccess, [ExportJob], [String])?
	private let initialTrack: UUID?
	var canReplace: Bool {
		guard let (access, _, names) = pending else { return false }
		return names.allSatisfy { name in
			let url = access.folder.appendingPathComponent(name)
			guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
				values.isRegularFile == true, values.isSymbolicLink != true else { return false }
			do { try ExportFileCommit.protectSources(sources, destination: url); return true }
			catch { return false }
		}
	}

	init(_ purpose: Purpose, origin: NSWindow?, name: String, project: TrimatoProject? = nil,
		projectURL: URL? = nil, bookmark: Data? = nil, urls: [UUID: URL], range: ProjectTimeRange? = nil, time: ProjectTime = .zero,
		formats: [ExportFormat] = [.h264MP4], audio: AudioExportContext? = nil, video: VideoExportContext? = nil,
		spatial: Bool = false, reason: String? = nil, track: UUID? = nil, clipCaptions: [CaptionCue] = []) {
		self.clipCaptions = clipCaptions
		initialTrack = track
		self.purpose = purpose
		self.origin = origin
		self.project = project
		self.projectURL = projectURL
		self.urls = urls
		self.time = time
		self.name = ExportNames.clean(name)
		marked = range
		useMarks = range != nil
		destination = ExportDestination(projectURL: projectURL, bookmark: bookmark ?? project?.recordingsFolderBookmark)
		let pictures = project.map { ProjectTrackExport.tracks($0, video: true) } ?? []
		let sounds = project.map { ProjectTrackExport.tracks($0, video: false) } ?? []
		chosen = track.map { [$0] } ?? Set((pictures + sounds).map(\.id))
		let hasVideo = formats.contains { !$0.isAudioOnly && $0 != .original }
		let hasAudio = formats.contains(where: \.isAudioOnly)
		if purpose == .project {
			kinds = (hasVideo && hasAudio ? [.movie] : []) + (hasVideo ? [.video] : []) +
				(hasAudio ? [.audio] : []) + (!sounds.isEmpty && !pictures.isEmpty ? [.separate] : [])
		} else {
			kinds = (hasVideo ? [.movie] : []) + (hasAudio ? [.audio] : [])
		}
		let initial: ExportKind = track.map { id in sounds.contains { $0.id == id } ? .audio : .video } ?? kinds.first ?? .movie
		kind = initial
		let first = initial == .audio ? formats.first(where: \.isAudioOnly) : formats.first
		let model = ExportFormatSelectionModel(selectedFormat: first ?? .h264MP4,
			hasCaptions: !clipCaptions.isEmpty || project?.captionTrack?.captionCues.isEmpty == false,
			hasDescriptions: project?.descriptionTranscriptTrack?.captionCues.isEmpty == false,
			hasChapters: project?.markerTrack?.markers.contains { $0.type == .chapter } == true)
		self.model = model
		model.videoContext = video
		model.audioContext = audio
		model.allFormats = formats
		model.originalAudio = !hasVideo && formats.contains(.original)
		if model.originalAudio { model.selectedFormat = .original }
		model.offersAudioChoice = spatial
		model.spatialUnavailableReason = reason
		if spatial && kind == .movie && reason == nil { model.audioMode = .saved }
		model.includeCaptions = purpose == .web && model.hasCaptions
		if purpose == .clip && !clipCaptions.isEmpty {
			clipFormatChange = model.$selectedFormat.sink { [weak model] format in
				if format == .original && model?.captionDelivery == .burnedIn { model?.captionDelivery = .webVTT }
			}
		}
		if track != nil {
			delivery = .tracks
			model.exportDescriptions = false
			model.exportChapters = false
			model.captionDelivery = .webVTT
		}
	}

	func present() {
		guard let origin, origin.isVisible, let open = Self.open else { return }
		if let existing = Self.windows.values.first(where: { $0.origin === origin && $0.purpose == purpose && $0.initialTrack == initialTrack && $0.marked == marked && $0.time == time && $0.valid() }) {
			open(id: Self.sceneID, value: existing.id)
			return
		}
		Self.windows[id] = self
		open(id: Self.sceneID, value: id)
	}

	func close() {
		task?.cancel()
		pending = nil
		Self.windows[id] = nil
		if let origin, origin.isVisible, NSApp.isActive, NSApp.keyWindow == nil { origin.makeKeyAndOrderFront(nil) }
	}

	var range: ProjectTimeRange? { useMarks ? marked : nil }
	var duration: Double? { (range?.duration ?? project?.duration)?.seconds }
	var canBurn: Bool { model.selectedFormat != .original && (kind == .movie || (kind == .video && delivery != .tracks)) }
	var tracks: [TimelineTrack] {
		guard let project, purpose == .project else { return [] }
		return (kind == .audio ? [] : ProjectTrackExport.tracks(project, video: true)) +
			(kind == .video ? [] : ProjectTrackExport.tracks(project, video: false))
	}
	var individual: Bool { kind == .separate || (kind != .movie && delivery != .full) }
	var outputs: [ProjectTrackExport] {
		if kind == .movie { return [.movie] }
		var result: [ProjectTrackExport] = []
		if kind != .separate && delivery != .tracks {
			result.append(kind == .audio ? .audio(nil) : .video(nil))
		}
		if individual {
			for track in tracks where chosen.contains(track.id) {
				result.append(track.kind == .audio ? .audio(track.id) : .video(track.id))
			}
		}
		return result
	}

	var soundFormat: ExportFormat { kind == .separate ? audioFormat : model.selectedFormat }
	var soundSettings: AudioExportSettings {
		if kind == .video { return .automatic }
		if kind == .separate {
			return model.audioContext?.selection(audioFormat.usesAAC ? model.compressed : model.lossless, format: audioFormat) ?? .automatic
		}
		return model.selectedSettings
	}
	var sound: AudioExportContext? {
		guard kind != .video, var value = kind == .separate ? model.audioContext : model.sound else { return nil }
		if let duration { value.duration = duration }
		return value
	}
	var picture: VideoExportContext? {
		guard var value = model.videoContext else { return nil }
		if let duration {
			value.duration = duration
			value.start = range?.start.cmTime ?? .zero
			if kind != .movie { value.estimateAsset = nil }
		}
		return value
	}
	var sources: [URL] {
		let originals = project?.media.compactMap { $0.originalPath.isEmpty ? nil : URL(fileURLWithPath: $0.originalPath) } ?? []
		let protected = Array(urls.values) + originals + additionalSources
		return Array(Set(protected + [projectURL].compactMap { $0 }))
	}

	func jobs() throws -> [ExportJob] {
		var base = ExportNames.clean(name)
		let ext: String
		switch purpose {
		case .frame: ext = "png"
		case .waveform: ext = waveformFormat.rawValue
		case .captions, .transcript: ext = textFormat.fileExtension
		case .web: ext = ""
		default: ext = model.selectedFormat == .original ? originalExtension : model.selectedFormat.fileExtension
		}
		if !ext.isEmpty && base.lowercased().hasSuffix("." + ext.lowercased()) { base.removeLast(ext.count + 1) }
		guard !base.isEmpty else { throw ExportProblem("Enter a file name.") }
		if individual && !tracks.contains(where: { chosen.contains($0.id) }) { throw ExportProblem("Select a track to export.") }
		let format = model.selectedFormat
		if let clip {
			let filename = format.filename(for: base, originalExtension: originalExtension)
			let mode = model.audioMode
			let settings = soundSettings
			let video = model.selectedVideo
			let captions: CaptionDelivery = model.includeCaptions && !clipCaptions.isEmpty ? model.captionDelivery : .none
			guard captions != .burnedIn || canBurn else { throw ExportProblem("Choose a converted video format to include captions in the picture.") }
			var jobs = [ExportJob(name: filename) { url, progress in
				try await clip(.init(format: format, url: url, captionDelivery: captions, audioMode: mode, settings: settings, video: video), progress)
			}]
			if let type = captions.sidecarFormat {
				jobs.append(.data(try CaptionFileCodec.encode(clipCaptions, format: type), name: base + "." + type.fileExtension, companion: .captions))
			}
			return jobs
		}
		if let waveform {
			let type = waveformFormat
			let options = waveformOptions
			return [ExportJob(name: base + "." + type.rawValue) { url, progress in try await waveform(url, type, options, progress) }]
		}
		guard var project else { throw ExportProblem("Reopen the project and choose Export again.") }
		let range = range
		let cues = CaptionFileCodec.cues(project.captionTrack?.captionCues ?? [], within: range)
		let descriptions = CaptionFileCodec.cues(project.descriptionTranscriptTrack?.captionCues ?? [], within: range)
		let include = model.hasCaptions && model.includeCaptions
		if (include || purpose == .captions) && project.captionTrack?.captionCues.contains(where: \.isDraft) == true {
			throw ExportProblem("Choose Timeline > Captions > Finalize Captions, then export again.")
		}
		if purpose == .captions || purpose == .transcript {
			let text = purpose == .captions ? cues : descriptions
			let data = try textFormat.captionFileFormat.map { try CaptionFileCodec.encode(text, format: $0) }
				?? CaptionFileCodec.encodePlainText(text, projectTitle: project.name)
			return [.data(data, name: base + "." + textFormat.fileExtension)]
		}
		let urls = urls
		let time = time
		if purpose == .frame {
			return [ExportJob(name: base + ".png") { url, _ in
				try await ProjectFrameExporter.png(project: project, mediaURLs: urls, at: time, captions: include).write(to: url)
			}]
		}
		let web = purpose == .web
		let captions: CaptionDelivery = include ? (web ? .webVTT : model.captionDelivery) : .none
		let chapters = model.hasChapters && model.exportChapters && kind != .audio
		let chapterData = chapters ? try ChapterFileCodec.encode(markers: project.markerTrack?.markers ?? [], duration: project.duration, within: range) : nil
		let transcript = !web && model.hasDescriptions && model.exportDescriptions
		let language = language
		if captions != .burnedIn {
			for index in project.tracks.indices where project.tracks[index].kind == .captions && project.tracks[index].recordingPurpose != .descriptionTranscript {
				project.tracks[index].captionCues = []
			}
		}
		let movie = project
		var names = ExportNames()
		var jobs: [ExportJob] = []
		for output in outputs {
			let format = output.isAudio ? soundFormat : format
			let track = tracks.first { $0.id == output.trackID }
			let filename = names.name(base, track: track?.name, ext: web ? "" : format.fileExtension)
			let settings = output.isAudio || output == .movie ? soundSettings : .automatic
			let video = output.isAudio ? .automatic : model.selectedVideo
			let mode = output == .movie ? model.audioMode : .highQualityStereo
			let snapshot = try output.snapshot(movie)
			let required = Set(snapshot.tracks.flatMap(\.clips).map(\.assetID) + snapshot.cutaways.map(\.assetID))
			if let missing = required.first(where: { urls[$0] == nil }) {
				throw ExportProblem(ExportFailure.offline(movie.asset(id: missing)?.name))
			}
			jobs.append(ExportJob(name: filename, directory: web) { [weak self] url, progress in
				let report = ExportReport(project: movie, format: format, audio: mode, range: range, destination: url,
					captions: captions, descriptions: transcript, chapters: chapters, web: web)
				if let id = output.trackID, let index = movie.tracks.firstIndex(where: { $0.id == id }) {
					report.event("Individual \(movie.tracks[index].kind.rawValue) track index=\(index)")
				}
				do {
					try await ExportReport.$current.withValue(report) {
						if web {
							try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
							try await ProjectFrameExporter.png(project: movie, mediaURLs: urls, at: time, captions: false).write(to: url.appendingPathComponent("poster.png"))
							try chapterData?.write(to: url.appendingPathComponent("chapters.txt"))
							if include { try CaptionFileCodec.encode(cues, format: .webVTT).write(to: url.appendingPathComponent("captions.vtt")) }
							let markup = WebVideoMarkup.fragment(title: movie.name, captions: include, language: language,
								languageName: Locale.current.localizedString(forLanguageCode: language) ?? language)
							try Data(markup.utf8).write(to: url.appendingPathComponent("embed.txt"))
						}
						try await ProjectExporter.export(project: movie, mediaURLs: urls, timeRange: range, format: format,
							to: web ? url.appendingPathComponent("video.mp4") : url, audioMode: mode, settings: settings, video: video,
							onRetry: { [weak self] in self?.status = "Retrying " + filename },
							progress: { report.progress($0); progress($0) }, preserveHDR: !web && AppPreferences.preserveHDR(),
							webOptimized: web, output: output)
					}
					report.finish(.completed)
				} catch is CancellationError {
					report.finish(.cancelled)
					throw CancellationError()
				} catch {
					report.failure(error)
					report.finish(.failed)
					self?.failureReport = await report.finalSnapshot()
					throw ExportProblem(ExportFailure.message(error, context: web ? .web : .project, report: report,
						retryFormat: format == .compactMP4 ? .h264MP4 : nil))
				}
			})
		}
		if !web {
			if let chapterData { jobs.append(.data(chapterData, name: base + ".chapters.txt", companion: .chapters)) }
			if let type = captions.sidecarFormat { jobs.append(.data(try CaptionFileCodec.encode(cues, format: type), name: base + "." + type.fileExtension, companion: .captions)) }
			if transcript { jobs.append(.data(try CaptionFileCodec.encode(descriptions, format: .webVTT), name: base + ".descriptions.vtt", companion: .descriptions)) }
		}
		return jobs
	}
}

extension ExportJob {
	static func data(_ data: Data, name: String, companion: ExportFailure.Companion? = nil) -> Self {
		Self(name: name, companion: companion) { url, _ in try data.write(to: url) }
	}
}

extension ExporterSession {
	enum Choice { case keep, replace }

	func cancelConfirmation() {
		pending = nil
		conflicts = []
	}

	func start(_ choice: Choice? = nil) {
		guard task == nil, let window = NSApp.keyWindow else { return }
		guard available() else {
			cancelConfirmation()
			issue = "Wait for the current export to finish."
			return
		}
		let saved = pending
		cancelConfirmation()
		progress = 0
		status = "Preparing export"
		task = Task {
			defer {
				running(nil)
				task = nil
			}
			var completed: [String] = []
			var current = ""
			var remaining: [ExportJob] = []
			do {
				guard origin?.isVisible == true, valid() else {
					throw ExportProblem("The edit changed. Close the Exporter and choose Export again.")
				}
				let jobs: [ExportJob]
				let access: ExportFolderAccess
				if let saved {
					access = saved.0
					jobs = saved.1
				} else {
					jobs = try self.jobs()
					access = try await destination.access(in: window)
				}
				defer { withExtendedLifetime(access) {} }
				try Task.checkCancellation()
				let folder = access.folder
				let manager = FileManager.default
				let existing = jobs.map(\.name).filter { manager.fileExists(atPath: folder.appendingPathComponent($0).path) }
				if !existing.isEmpty && (choice == nil || (choice == .replace && existing != saved?.2)) {
					pending = (access, jobs, existing)
					conflicts = existing
					return
				}
				let destinations = try ExportBatch.targets(names: jobs.map(\.name), folder: folder,
					keepBoth: choice == .keep, sources: sources)
				if model.offersAudioChoice && kind == .movie && model.spatialUnavailableReason == nil {
					UserDefaults.standard.set(model.audioMode.rawValue, forKey: ExportAudioMode.preferenceKey)
				}
				try Task.checkCancellation()
				let stage = folder.appendingPathComponent(".Trimato-" + UUID().uuidString, isDirectory: true)
				try manager.createDirectory(at: stage, withIntermediateDirectories: false)
				defer { try? manager.removeItem(at: stage) }
				remaining = jobs
				for (index, job) in jobs.enumerated() {
					try Task.checkCancellation()
					let target = destinations[index]
					current = target.lastPathComponent
					status = "Exporting \(index + 1) of \(jobs.count), \(current)"
					let staged = stage.appendingPathComponent(current)
					try await job.render(staged) { value in
						let next = (Double(index) + min(0.99, max(0, value))) / Double(jobs.count)
						if abs(next - self.progress) >= 0.001 { self.progress = next }
					}
					try Task.checkCancellation()
					if job.directory || choice != .replace || !existing.contains(current) {
						try manager.moveItem(at: staged, to: target)
					} else {
						try ExportFileCommit.protectSources(sources, destination: target)
						try ExportFileCommit.commit(staged, to: target)
					}
					completed.append(current)
					remaining.removeFirst()
				}
				progress = 1
				InterfaceSounds.shared.exportCompleted()
				ExportNotificationCenter.postExportCompleted(filename: completed.count == 1 ? current : "\(completed.count) files")
				finished = true
			} catch {
				if error is CancellationError && completed.isEmpty { return }
				if let filename = completed.last, !remaining.isEmpty, remaining.allSatisfy({ $0.companion != nil }) {
					issue = ExportFailure.partial(filename: filename, remaining: remaining.compactMap(\.companion), error: error)
					return
				}
				let part = completed.isEmpty ? "" : (completed.count == 1 ? "Saved one file. " : "Saved \(completed.count) files. ")
				let message = error is CancellationError ? "Export canceled." :
					(error as? ExportProblem)?.message ?? ExportFailure.message(error, context: context)
				issue = part + (current.isEmpty ? "" : current + ". ") + message
			}
		}
		running(task)
	}
}

nonisolated enum ExportBatch {
	static func targets(names: [String], folder: URL, keepBoth: Bool, sources: [URL]) throws -> [URL] {
		var used = Set<String>()
		return try names.map { name in
			guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
				throw ExportProblem("Enter a file name without slashes.")
			}
			let original = folder.appendingPathComponent(name)
			var target = original
			var n = 2
			while used.contains(target.lastPathComponent.lowercased()) || (keepBoth && FileManager.default.fileExists(atPath: target.path)) {
				let ext = original.pathExtension
				target = folder.appendingPathComponent(original.deletingPathExtension().lastPathComponent + " \(n)" + (ext.isEmpty ? "" : "." + ext))
				n += 1
			}
			used.insert(target.lastPathComponent.lowercased())
			if FileManager.default.fileExists(atPath: target.path) {
				try ExportFileCommit.protectSources(sources, destination: target)
			} else if sources.contains(where: { $0.standardizedFileURL == target.standardizedFileURL }) {
				throw ExportProblem("Choose a file name that differs from the original media.")
			}
			return target
		}
	}
}
