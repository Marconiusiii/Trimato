import Foundation
import Darwin

nonisolated struct CaptionWatch: Equatable, Sendable {
	let id: UUID
	let reference: MediaFileReference
	let folder: URL?
	let folderBookmark: Data?
	let limit: ProjectTime
	let trackID: UUID?
	let editingID: UUID?

	enum Update: Sendable {
		case missing, invalid, captions([CaptionCue])
	}

	static func read(_ url: URL, limit: ProjectTime) throws -> CaptionFileCodec.Import {
		guard let format = CaptionFileFormat.format(for: url) else { throw CaptionFileError.unsupportedFormat }
		var error: NSError?
		var result: Result<Data, Error>?
		NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { coordinated in
			result = Result { try Data(contentsOf: coordinated) }
		}
		if let error { throw error }
		guard let result else { throw CaptionFileError.unreadableText }
		return try CaptionFileCodec.read(data: result.get(), format: format, limit: limit)
	}

	// Watch the open file, not the parent directory, which may be outside the sandbox.
	// A rename or deletion invalidates that descriptor. Resolve and attach to the replacement.
	@concurrent
	func observe(_ receive: @escaping @MainActor @Sendable (Update) -> Void) async {
		var missing = false
		while !Task.isCancelled {
			let location = reference.resolve(folder: folder, folderBookmark: folderBookmark)
			guard let url = location else {
				if !missing { await receive(.missing); missing = true }
				try? await Task.sleep(for: .seconds(1))
				continue
			}
			let access = url.startAccessingSecurityScopedResource()
			defer { if access { url.stopAccessingSecurityScopedResource() } }
			let descriptor = open(url.path, O_EVTONLY)
			guard descriptor >= 0 else {
				if !missing { await receive(.missing); missing = true }
				try? await Task.sleep(for: .seconds(1))
				continue
			}
			missing = false
			let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
			let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
				eventMask: [.write, .extend, .delete, .rename, .revoke, .attrib], queue: .global(qos: .utility))
			watcher.setEventHandler { signal.yield(()) }
			watcher.setCancelHandler { close(descriptor); signal.finish() }
			watcher.resume()
			defer { watcher.cancel() }
			var original = stat()
			var current = stat()
			guard fstat(descriptor, &original) == 0 else { return }
			// Wait for an editor's bursts of writes to settle before parsing.
			do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
			guard stat(url.path, &current) == 0, original.st_ino == current.st_ino,
				current.st_size == original.st_size,
				current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
				current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { continue }
			let parsed = try? Self.read(url, limit: limit)
			guard !Task.isCancelled, stat(url.path, &current) == 0,
				current.st_ino == original.st_ino, current.st_size == original.st_size,
				current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
				current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { continue }
			if let parsed, parsed.issues.isEmpty, !parsed.cues.isEmpty {
				await receive(.captions(parsed.cues))
			} else { await receive(.invalid) }
			for await _ in events { break }
		}
	}
}
