import AppKit

nonisolated enum ExportDestinationMode: String, CaseIterable {
	case project = "Project Folder"
	case custom = "Custom Folder"
	case choose = "Choose When Exporting"
}

nonisolated struct ExportProblem: LocalizedError {
	let message: String
	init(_ message: String) { self.message = message }
	var errorDescription: String? { message }
}

@MainActor
struct ExportDestination {
	let folder: URL?
	let label: String
	private let grant: URL?
	private let projectParent: URL?
	private let defaults: UserDefaults
	private let mode: ExportDestinationMode
	private let unavailable: Bool

	private static func key(_ parent: URL) -> String {
		AppPreferenceKey.exportProjectAccess + parent.standardizedFileURL.path
	}

	private static func projectGrant(for parent: URL, bookmark: Data?, defaults: UserDefaults) -> URL? {
		let projectKey = key(parent)
		for candidate in [projectKey, AppPreferenceKey.exportLast, AppPreferenceKey.exportCustom] {
			if let url = grantURL(defaults.data(forKey: candidate), refresh: candidate, defaults: defaults),
				url.standardizedFileURL == parent { return url }
		}
		guard let url = grantURL(bookmark, refresh: projectKey, defaults: defaults),
			url.standardizedFileURL == parent else { return nil }
		return url
	}

	static func grantURL(_ data: Data?, refresh key: String, defaults: UserDefaults) -> URL? {
		guard let data else { return nil }
		var stale = false
		guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
			relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
		if stale {
			let scoped = url.startAccessingSecurityScopedResource()
			defer { if scoped { url.stopAccessingSecurityScopedResource() } }
			try? remember(url, key: key, defaults: defaults)
		}
		return url
	}

	static func remember(_ url: URL, key: String, defaults: UserDefaults = .standard) throws {
		let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
		defaults.set(data, forKey: key)
		defaults.set(url.path, forKey: key + ".path")
	}

	init(projectURL: URL? = nil, bookmark: Data? = nil, override: URL? = nil, defaults: UserDefaults = .standard) {
		self.defaults = defaults
		let choice = ExportDestinationMode(rawValue: defaults.string(forKey: AppPreferenceKey.exportDestination) ?? "") ?? .choose
		mode = choice == .project && projectURL == nil ? .choose : choice
		if let override {
			folder = override
			grant = override
			projectParent = nil
			unavailable = false
		} else if choice == .project, let parent = projectURL?.deletingLastPathComponent().standardizedFileURL {
			projectParent = parent
			folder = parent.appendingPathComponent("Exports", isDirectory: true)
			grant = Self.projectGrant(for: parent, bookmark: bookmark, defaults: defaults)
			unavailable = false
		} else {
			projectParent = nil
			let key = choice == .custom ? AppPreferenceKey.exportCustom : AppPreferenceKey.exportLast
			let url = Self.grantURL(defaults.data(forKey: key), refresh: key, defaults: defaults)
			let saved = defaults.string(forKey: key + ".path")
			unavailable = url == nil && (saved != nil || defaults.data(forKey: key) != nil)
			grant = url
			folder = url ?? saved.map { URL(fileURLWithPath: $0, isDirectory: true) }
		}
		if let folder {
			let name = Self.displayName(for: folder)
			label = unavailable ? name + " (unavailable)" : name
		} else {
			label = unavailable ? "Folder unavailable" : "Choose Folder…"
		}
	}

	static func displayName(for folder: URL) -> String {
		let manager = FileManager.default
		let home = URL(fileURLWithPath: NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory(), isDirectory: true)
		let parent = folder.deletingLastPathComponent()
		let components = folder.pathComponents
		let names = manager.componentsToDisplay(forPath: folder.path)
		let leaf = names?.last ?? manager.displayName(atPath: folder.path)
		if parent.path == home.path || components.count <= 2 { return leaf }
		// A user-selected folder can be outside the app container even for a standard home folder.
		if parent.lastPathComponent == NSUserName(),
			manager.urls(for: .userDirectory, in: .localDomainMask).contains(where: { $0.path == parent.deletingLastPathComponent().path }) {
			return leaf
		}
		if components[1] == "Volumes", components.count <= 4 {
			if components.count == 3 { return leaf }
			let volume = URL(fileURLWithPath: "/Volumes", isDirectory: true).appendingPathComponent(components[2])
			return manager.displayName(atPath: volume.path) + ", " + leaf
		}
		let container = names?.dropLast().last ?? manager.displayName(atPath: parent.path)
		return container + ", " + leaf
	}

	static func choose(in window: NSWindow, initial: URL?, title: String = "Choose Export Destination") async -> URL? {
		let panel = NSOpenPanel()
		panel.title = title
		panel.prompt = "Choose"
		panel.canChooseFiles = false
		panel.canChooseDirectories = true
		panel.canCreateDirectories = true
		panel.allowsMultipleSelection = false
		panel.directoryURL = initial
		guard await panel.beginSheetModal(for: window) == .OK else { return nil }
		return panel.url
	}

	func access(in window: NSWindow) async throws -> ExportFolderAccess {
		guard !unavailable, let folder else {
			throw ExportProblem("Choose an available folder using Export Destination.")
		}
		var root = grant
		if let expected = projectParent, root == nil {
			if let saved = Self.projectGrant(for: expected, bookmark: nil, defaults: defaults) {
				return try ExportFolderAccess(root: saved, folder: folder, create: true)
			}
			let title = "Allow Trimato to create Exports in “\(expected.lastPathComponent)”"
			guard let chosen = await Self.choose(in: window, initial: expected, title: title) else { throw CancellationError() }
			try Task.checkCancellation()
			guard chosen.standardizedFileURL == expected.standardizedFileURL else {
				throw ExportProblem("Choose “\(expected.lastPathComponent)” to use its Exports folder, or change Export Destination.")
			}
			root = chosen
			do { try Self.remember(chosen, key: Self.key(expected), defaults: defaults) }
			catch { throw ExportProblem("Trimato couldn’t remember the project folder. Choose another export destination.") }
		}
		return try ExportFolderAccess(root: root ?? folder, folder: folder, create: projectParent != nil)
	}

	var canExport: Bool { folder != nil && !unavailable }

	func selecting(_ url: URL) throws -> Self {
		_ = try ExportFolderAccess(root: url, folder: url, create: false)
		if mode == .choose {
			do { try Self.remember(url, key: AppPreferenceKey.exportLast, defaults: defaults) }
			catch { throw ExportProblem("Trimato couldn’t remember this folder. Choose another export destination.") }
		}
		return Self(override: url, defaults: defaults)
	}
}

final class ExportFolderAccess {
	let folder: URL
	private let root: URL
	private let scoped: Bool

	init(root: URL, folder: URL, create: Bool) throws {
		self.folder = folder
		self.root = root
		scoped = root.startAccessingSecurityScopedResource()
		let manager = FileManager.default
		if create && !manager.fileExists(atPath: folder.path) {
			do { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
			catch { throw ExportProblem("Trimato couldn’t create the Exports folder. Choose a writable export destination.") }
		}
		guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
			values.isDirectory == true, !create || values.isSymbolicLink != true,
			manager.isWritableFile(atPath: folder.path) else {
			throw ExportProblem("Trimato can’t save to “\(folder.lastPathComponent)”. Connect the drive or choose a writable folder.")
		}
	}

	deinit { if scoped { root.stopAccessingSecurityScopedResource() } }
}
