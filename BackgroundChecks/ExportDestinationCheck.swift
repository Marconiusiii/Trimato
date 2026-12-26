import AppKit
@testable import Trimato

@main struct ExportDestinationCheck {
	@MainActor static func main() throws {
		precondition(NSApp == nil)
		let manager = FileManager.default
		let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let defaults = UserDefaults(suiteName: root.lastPathComponent)!
		let custom = root.appendingPathComponent("Custom", isDirectory: true)
		let last = root.appendingPathComponent("Last", isDirectory: true)
		try manager.createDirectory(at: custom, withIntermediateDirectories: true)
		try manager.createDirectory(at: last, withIntermediateDirectories: false)
		defer {
			defaults.removePersistentDomain(forName: root.lastPathComponent)
			try? manager.removeItem(at: root)
		}
		let home = URL(fileURLWithPath: NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory(), isDirectory: true)
		let movies = home.appendingPathComponent("Movies", isDirectory: true)
		precondition(ExportDestination.displayName(for: movies) == manager.displayName(atPath: movies.path))
		let selectedMovies = URL(fileURLWithPath: "/Users/\(NSUserName())/Movies", isDirectory: true)
		precondition(ExportDestination.displayName(for: selectedMovies) == manager.displayName(atPath: selectedMovies.path))
		let nested = movies.appendingPathComponent("Buddy the Cat/Exports", isDirectory: true)
		precondition(ExportDestination.displayName(for: nested) == "Buddy the Cat, Exports")
		let drive = URL(fileURLWithPath: "/Volumes/External SSD/Finished Videos", isDirectory: true)
		precondition(ExportDestination.displayName(for: drive) == "External SSD, Finished Videos")
		let project = root.appendingPathComponent("A.trimato")
		let another = custom.appendingPathComponent("B.trimato")
		let initial = ExportDestination(projectURL: project, defaults: defaults)
		precondition(initial.folder == nil && initial.label == "Choose Folder…" && !initial.canExport)
		let chosen = try initial.selecting(last)
		precondition(chosen.folder == last && chosen.canExport)
		// Reopen before any job completes. Cancel and failure must keep this choice.
		precondition(defaults.data(forKey: AppPreferenceKey.exportLast) != nil)
		func verify(_ project: URL?, _ expected: URL) {
			let destination = ExportDestination(projectURL: project, defaults: defaults)
			precondition(destination.folder?.standardizedFileURL == expected.standardizedFileURL, destination.label)
			precondition(!destination.label.contains("unavailable"))
			precondition(!destination.label.contains("~/") && !destination.label.contains("/"))
		}
		verify(another, last)
		defaults.set(ExportDestinationMode.custom.rawValue, forKey: AppPreferenceKey.exportDestination)
		try ExportDestination.remember(custom, key: AppPreferenceKey.exportCustom, defaults: defaults)
		verify(project, custom)
		let once = try ExportDestination(projectURL: project, defaults: defaults).selecting(root)
		precondition(once.folder == root)
		verify(another, custom)
		defaults.set(ExportDestinationMode.project.rawValue, forKey: AppPreferenceKey.exportDestination)
		let exports = root.appendingPathComponent("Exports", isDirectory: true)
		verify(project, exports)
		verify(another, custom.appendingPathComponent("Exports", isDirectory: true))
		verify(nil, last)
		precondition(!manager.fileExists(atPath: exports.path))
		_ = try ExportFolderAccess(root: root, folder: exports, create: true)
		precondition(manager.fileExists(atPath: exports.path))
		let file = exports.appendingPathComponent("Source.mov")
		try Data([42]).write(to: file)
		let targets = try ExportBatch.targets(names: ["Source.mov", "Source 2.mov"], folder: exports, keepBoth: true, sources: [file])
		precondition(Set(targets).count == 2 && !targets.contains(file))
		do {
			_ = try ExportBatch.targets(names: ["Source.mov"], folder: exports, keepBoth: false, sources: [file])
			fatalError("Allowed overwriting source")
		} catch {}
		for name in ["..", "a/b", ""] {
			do {
				_ = try ExportBatch.targets(names: [name], folder: exports, keepBoth: true, sources: [])
				fatalError("Unsafe name")
			} catch {}
		}
		defaults.set(ExportDestinationMode.choose.rawValue, forKey: AppPreferenceKey.exportDestination)
		verify(project, last)
		defaults.set(Data([0]), forKey: AppPreferenceKey.exportLast)
		let unavailable = ExportDestination(defaults: defaults)
		precondition(!unavailable.canExport && unavailable.label.contains("unavailable"))
		_ = try unavailable.selecting(last)
		verify(another, last)
		precondition(NSApp == nil)
		print("PASS destination modes, cross-project recall, invalid permission, safe conflicts")
	}
}
