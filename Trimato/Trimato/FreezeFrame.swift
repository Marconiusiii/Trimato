import Foundation
import ImageIO
import SwiftUI

nonisolated struct FreezeFrameRequest: Identifiable {
	let id = UUID()
	let trackID: UUID
	let clip: TimelineClip
	let time: ProjectTime

	static func duration(from text: String) -> ProjectTime? {
		let valueText = text.trimmingCharacters(in: .whitespacesAndNewlines)
			.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
		guard let value = Double(valueText), (0.01...86_400).contains(value) else { return nil }
		return ProjectTime(seconds: value)
	}

	static func imageSourceDuration(for duration: ProjectTime, frameRate: Double) -> ProjectTime {
		// The still renderer writes whole video frames. Leave enough source media
		// to trim the timeline clip to its requested duration between frames.
		let rate = max(frameRate, 1)
		let completeFrames = (duration.seconds * rate).rounded(.up)
		return max(duration, ProjectTime(seconds: min(completeFrames / rate, 86_400)))
	}

	@concurrent static func imageAsset(_ png: Data, duration: ProjectTime, frameRate: Double) async throws -> MediaAssetRecord {
		guard let source = CGImageSourceCreateWithData(png as CFData, nil),
		      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
		      let width = properties[kCGImagePropertyPixelWidth] as? Int,
		      let height = properties[kCGImagePropertyPixelHeight] as? Int else {
			throw MediaSourceError.unreadable("Trimato could not read the captured frame. Try adding the freeze frame again.")
		}
		return MediaAssetRecord(name: "Freeze Frame", originalPath: "", duration: imageSourceDuration(for: duration, frameRate: frameRate),
			naturalWidth: width, naturalHeight: height, frameRate: frameRate, hasAudio: false,
			sourceEdit: [SourceSegment(sourceRange: ProjectTimeRange(start: .zero, duration: duration))],
			playbackMode: .nativePassthrough, image: ImageAppearance(), embeddedFreezeFramePNG: png)
	}

	static func playbackURL(for asset: MediaAssetRecord, owner: UUID) throws -> URL {
		guard let png = asset.embeddedFreezeFramePNG else { throw ProjectTimelineError.sourceAssetNotFound }
		let directory = try TemporaryMediaSession.directory(named: "FreezeFrames")
		let url = directory.appendingPathComponent("\(owner.uuidString)-\(asset.id.uuidString).png")
		if !FileManager.default.isReadableFile(atPath: url.path) { try png.write(to: url, options: .atomic) }
		return url
	}

	func capture(in project: TrimatoProject, sourceURL: URL) async throws -> Data {
		guard var track = project.track(id: trackID) else { throw ProjectTimelineError.trackNotFound }
		var picture = project
		var source = clip
		source.timelineStart = .zero
		source.linkedClipID = nil
		track.clips = [source]
		track.isMuted = false
		picture.tracks = [track]
		picture.cutaways = []
		picture.transitions = []
		picture.synchronizeTracksToLegacyTimeline()
		return try await ProjectFrameExporter.png(project: picture, mediaURLs: [source.assetID: sourceURL],
			at: time - clip.timelineStart, captions: false)
	}
}

struct FreezeFrameDurationSheet: View {
	let cancel: () -> Void
	let confirm: (ProjectTime) -> Void
	@State private var duration = 1.0.formatted(.number.grouping(.never).precision(.fractionLength(1)))
	@FocusState private var editingDuration: Bool

	var body: some View {
		let parsedDuration = FreezeFrameRequest.duration(from: duration)
		VStack(alignment: .leading, spacing: 16) {
			Text("Freeze Frame Duration").font(.headline)
			TransitionDurationField(text: $duration)
				.focused($editingDuration)
				.defaultFocus($editingDuration, true)
			HStack {
				Spacer()
				Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
				Button("OK") {
					if let parsedDuration { confirm(parsedDuration) }
				}
				.keyboardShortcut(.defaultAction)
				.disabled(parsedDuration == nil)
			}
		}
		.padding(20)
		.frame(width: 320)
	}
}
