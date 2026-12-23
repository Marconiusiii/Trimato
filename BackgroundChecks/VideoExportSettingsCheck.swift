import AppKit
import AVFoundation
@testable import Trimato

@main struct VideoExportSettingsCheck {
	@MainActor static func main() async {
		setbuf(stdout, nil)
		precondition(NSApp == nil)
		do {
			let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: root) }
			try await run(root)
			precondition(NSApp == nil)
		} catch { print("FAIL", error); exit(1) }
	}

	@MainActor static func run(_ root: URL) async throws {
		let model = ExportFormatSelectionModel(selectedFormat: .h264MP4, hasCaptions: true)
		model.allFormats = ExportFormat.projectFormats
		precondition(model.availableFormats.count == 9)
		model.offersAudioChoice = true
		model.audioMode = .preserveSpatial
		precondition(!model.availableFormats.contains(.h264MP4))
		model.audioMode = .highQualityStereo
		precondition(model.availableFormats.count == 9)
		for (w,h) in [(1920,1080),(1080,1920),(1080,1350),(1080,1080)] {
			let size = CGSize(width: w, height: h)
			let scaled = VideoExportSettings(resolution: 1080).size(CGSize(width: w*2, height: h*2))
			precondition(size == scaled)
		}
		for format in model.availableFormats {
			model.selectedFormat = format
			model.video = .init(quality: .high, resolution: 720, fps: 120)
			precondition(model.selectedVideo.resolution == 720 && model.selectedVideo.fps == 120)
			precondition((model.selectedVideo.quality == .automatic) == format.isProRes)
		}
		model.audioOnly = true
		precondition(model.selectedVideo == .automatic)
		for rate in VideoExportCapabilities.rates {
			precondition(abs(1 / VideoExportSettings.interval(rate).seconds - rate) < 0.0001)
		}
		if CommandLine.arguments.count == 3 {
			let url = URL(fileURLWithPath: CommandLine.arguments[2])
			let project = try ProjectDocument.decodeProject(from: FileWrapper(url: url, options: .immediate))
			let urls = Dictionary(uniqueKeysWithValues: project.media.filter { !$0.originalPath.isEmpty }.map { ($0.id, URL(fileURLWithPath: $0.originalPath)) })
			let policy = try await VideoColorPolicy.resolve(project: project, urls: urls, preserveHDR: true)
			precondition(policy == .hlg)
			do {
				_ = try await SpatialAudioPlan.project(project, urls: urls)
				preconditionFailure("Expected incompatible mix")
			} catch is SpatialAudioError {}
			let context = VideoExportContext.project(project, range: nil, hdr: true)!
			precondition(context.size == CGSize(width: 3840, height: 2160))
			print("PASS saved HDR project, spatial incompatibility, duration", context.duration)
		}
		print("PASS video settings")
	}

}
