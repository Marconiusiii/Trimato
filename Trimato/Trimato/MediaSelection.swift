import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// File selection is shared; decoding still determines whether a particular
/// file is readable. Extra extensions preserve Trimato's FFmpeg import support.
nonisolated enum MediaSelection {
    static let additionalExtensions = ["mkv", "webm", "ts", "mts", "m2ts", "vob", "wmv", "flv"]

	// Ask this Mac which image readers are installed. These types are candidates,
	// not a guarantee that any individual file can be decoded.
	static let imageTypes: [UTType] = {
		let identifiers = (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []) + NSImage.imageTypes
		let types = identifiers.compactMap { UTType($0) }.filter { $0.conforms(to: .image) }
		return Array(Set(types + [.svg, .pdf])).sorted { $0.identifier < $1.identifier }
	}()

    static func isImage(_ url: URL) -> Bool {
		guard url.isFileURL else { return false }
		if let type = UTType(filenameExtension: url.pathExtension), !type.isDynamic {
			return imageTypes.contains { type.conforms(to: $0) }
		}
		guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return false }
		return imageTypes.contains { type.conforms(to: $0) }
    }

    static var mediaTypes: [UTType] {
        [.movie, .audio] + imageTypes + additionalExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    static func isSupportedMedia(_ url: URL, contentType: UTType? = nil) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() != "trimato" else { return false }
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .nameKey, .isDirectoryKey])
        guard values?.isDirectory != true else { return false }
        let resourceExtension = values?.name.map { ($0 as NSString).pathExtension }
        let ext = resourceExtension.flatMap { $0.isEmpty ? nil : $0 } ?? url.pathExtension
        if additionalExtensions.contains(ext.lowercased()) { return true }
        let types = [contentType, values?.contentType, UTType(filenameExtension: ext)].compactMap { $0 }
        return types.contains { type in type.conforms(to: .movie) || type.conforms(to: .audio) || imageTypes.contains { type.conforms(to: $0) } }
    }

    @MainActor static func configure(_ panel: NSOpenPanel, importing: Bool = false) {
        panel.allowedContentTypes = (importing ? mediaTypes : [.movie, .audio] + additionalExtensions.compactMap { UTType(filenameExtension: $0) }) + (importing ? [.subRipCaption, .webVTTCaption, .folder] : [])
        panel.treatsFilePackagesAsDirectories = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = importing
        panel.allowsMultipleSelection = importing
        panel.resolvesAliases = true
    }
}
