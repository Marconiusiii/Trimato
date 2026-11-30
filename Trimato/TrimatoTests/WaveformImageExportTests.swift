import AVFoundation
import AppKit
import Foundation
import ImageIO
import Testing
@testable import Trimato

@MainActor
private final class ClipExportProgressCheck: ClipPreviewProgressPresenting {
	private(set) var session: OperationProgressWindowSession?
	private(set) var completed: OperationProgressOutcome?
	private(set) var finishCount = 0

	func present(_ operation: OperationProgress, returnWindow: NSWindow?) -> UUID {
		let session = OperationProgressWindowSession(operation: operation, postsAnnouncements: false)
		self.session = session
		return session.id
	}

	func update(_ operation: OperationProgress, id: UUID) -> Bool {
		guard let session, session.id == id else { return false }
		session.update(operation)
		return true
	}

	func finish(id: UUID, outcome: OperationProgressOutcome, dismissed: @escaping () -> Void) {
		guard let session, session.id == id else { return }
		finishCount += 1
		completed = outcome
		session.finish(outcome: outcome, dismissed: dismissed)
	}
}

struct WaveformImageExportTests {
	@MainActor
	@Test(arguments: [OperationProgressOutcome.completed, .cancelled, .failed])
	func exportFinishesItsProgressBeforeReportingTheResult(expected: OperationProgressOutcome) async throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: directory) }
		let source = directory.appendingPathComponent("Source.wav")
		let output = directory.appendingPathComponent("Waveform.svg")
		try writeFixture(to: source)
		let progress = ClipExportProgressCheck()
		var feedback: [String] = []
		var announcements: [String] = []
		let model = VideoPlayerViewModel(announcementHandler: { announcements.append($0) }, exportProgressPresenter: progress,
			exportCompletionFeedback: { feedback.append($0) })
		model.runClipExport(outputURL: output, status: "Exporting waveform image", progressTitle: "Exporting Waveform Image",
			initialProgress: 0, failureTitle: "Waveform Image Could Not Be Exported", returnWindow: nil) { report in
			report(0.87)
			switch expected {
			case .completed:
				try await WaveformImageExporter.export(asset: AVURLAsset(url: source), sourceRanges: [range(1, 2)],
					protecting: source, format: .svg, to: output, progress: { _ in })
			case .cancelled:
				try await Task.sleep(for: .seconds(5))
			case .failed:
				throw CocoaError(.fileWriteNoPermission)
			}
		}
		let session = try #require(progress.session)
		if expected == .cancelled {
			for _ in 0..<100 where session.progress != 0.87 { try await Task.sleep(for: .milliseconds(10)) }
			try #require(session.progress == 0.87)
			session.cancel()
		}
		for _ in 0..<200 where progress.completed == nil { try await Task.sleep(for: .milliseconds(10)) }
		try #require(progress.completed == expected)
		#expect(progress.finishCount == 1 && session.isFinished && !session.canCancel)
		#expect(session.progress == (expected == .completed ? 1 : 0.87))
		#expect(model.isExporting && feedback.isEmpty && model.exportErrorMessage == nil)
		#expect(!announcements.contains("Export complete"))
		#expect(FileManager.default.fileExists(atPath: output.path) == (expected == .completed))
		session.completeDismissal()
		session.completeDismissal()
		#expect(!model.isExporting)
		#expect(feedback == (expected == .completed ? [output.lastPathComponent] : []))
		#expect(announcements.filter { $0 == "Export complete" }.count == (expected == .completed ? 1 : 0))
		if expected == .completed { #expect(model.exportStatus == nil) }
		#expect((model.exportErrorMessage != nil) == (expected == .failed))
	}

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 48_000)
    }

    private func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: time(start), end: time(end))
    }

    @Test func waveformUsesTheEditedRange() {
        let timeline = ClipEditTimeline(sourceRanges: [range(1, 3), range(4, 5)])
        #expect(WaveformImageExporter.sourceRanges(in: timeline, inMarker: nil, outMarker: nil) == timeline.sourceRanges)
        #expect(WaveformImageExporter.sourceRanges(in: timeline, inMarker: time(0.5), outMarker: time(2.5)) ==
                [range(1.5, 3), range(4, 4.5)])
        for (start, end) in [(nil, time(2)), (time(1), nil), (time(2), time(1)), (time(1), time(4)), (time(-1), time(1))] {
            #expect(WaveformImageExporter.sourceRanges(in: timeline, inMarker: start, outMarker: end).isEmpty)
        }
    }

	@Test(arguments: [WaveformImageOptions.Detail.moreDetail, .widerSpacing])
	func realAudioExportsMatchingVectorAndGrayscaleArtwork(detail: WaveformImageOptions.Detail) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Fixture.wav")
        try writeFixture(to: source)
        let original = try Data(contentsOf: source)
        let selected = [range(1.5, 3), range(4, 4.5)]
        let asset = AVURLAsset(url: source)
		let options = WaveformImageOptions(detail: detail)
		let waveform = try await WaveformImageExporter.analyze(asset: asset, sourceRanges: selected, options: options)
        #expect(abs(waveform.duration - 2) < 0.001)
		let count = detail.rawValue
		try #require(waveform.samples.count == count)
        #expect((0.37...0.43).contains(waveform.samples[5]))
		#expect(waveform.samples[count / 2] == 0)
		#expect(waveform.samples[count - 4] > 0.98)

        let svg = directory.appendingPathComponent("Waveform.svg")
        try Data("old image".utf8).write(to: svg)
        try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
			format: .svg, to: svg, options: options, progress: { _ in })
        let xml = try XMLDocument(contentsOf: svg)
        let root = try #require(xml.rootElement())
        #expect(root.name == "svg")
        #expect(root.attribute(forName: "width")?.stringValue == "11in")
        #expect(root.attribute(forName: "height")?.stringValue == "8.5in")
		#expect(root.attribute(forName: "viewBox")?.stringValue == "0 0 1100 850")
        #expect(root.elements(forName: "title").first?.stringValue == "Audio waveform")
        #expect(root.elements(forName: "desc").first?.stringValue?.isEmpty == false)
        let style = try #require(root.elements(forName: "style").first?.stringValue)
		let sampleStroke = count == 60 ? 4 : 5
		#expect(style.contains(".waveform {\n\t\tstroke: gray;\n\t\tstroke-width: \(sampleStroke);"))
		#expect(style.contains(".centerline {\n\t\tstroke: black;\n\t\tstroke-width: 5;"))
        let graphics = (root.children ?? []).compactMap { $0 as? XMLElement }
            .filter { ["rect", "g", "line"].contains($0.name ?? "") }
        #expect(graphics.compactMap { $0.attribute(forName: "id")?.stringValue } ==
                ["background", "waveform-samples", "centerline"])
        let background = try #require(graphics.first(where: { $0.name == "rect" }))
        let samples = try #require(graphics.first(where: { $0.name == "g" }))
        let centerline = try #require(graphics.first(where: { $0.name == "line" }))
        #expect(background.attribute(forName: "fill")?.stringValue == "white")
		#expect(background.attribute(forName: "width")?.stringValue == "1100")
		#expect(background.attribute(forName: "height")?.stringValue == "850")
        #expect(samples.attribute(forName: "class")?.stringValue == "waveform")
        #expect(centerline.attribute(forName: "class")?.stringValue == "centerline")
		#expect(centerline.attribute(forName: "y1")?.stringValue == "350")
		#expect(centerline.attribute(forName: "y2")?.stringValue == "350")
        let lines = samples.elements(forName: "line")
        let nonSilent = waveform.samples.enumerated().filter { $0.element > 0 }
        #expect(lines.count == nonSilent.count)
        var previousX: Double?
        for (line, sample) in zip(lines, nonSilent) {
            let x = try coordinate("x1", in: line)
            let y1 = try coordinate("y1", in: line)
            let y2 = try coordinate("y2", in: line)
            #expect(line.attribute(forName: "id")?.stringValue == "sample-\(sample.offset + 1)")
            #expect(x == (try coordinate("x2", in: line)))
			#expect(abs(x - (52.5 + 995 * Double(sample.offset) / Double(count - 1))) < 0.006)
			#expect(abs((y2 - y1) / 2 - Double(sample.element) * 297.5) < 0.006)
			#expect(abs((y1 + y2) / 2 - 350) < 0.006)
			#expect(y1 >= 52.5 && y2 <= 647.5)
            if let previousX {
				#expect((x - previousX - Double(sampleStroke)) / 100 * 25.4 > 3.2)
            }
            previousX = x
        }
        let svgSource = try String(contentsOf: svg, encoding: .utf8)
		#expect(svgSource.split(separator: "\n").allSatisfy { !$0.drop(while: { $0 == "\t" }).hasPrefix(" ") })
        let sampleSourceLines = svgSource.split(separator: "\n").filter { $0.contains("<line id=\"sample-") }
        #expect(sampleSourceLines.count == lines.count)
		#expect(svgSource.contains("Add braille here. The blank band runs from y=650 to y=800."))

        let png = directory.appendingPathComponent("Waveform.png")
        try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
			format: .png, to: png, options: options, progress: { _ in })
        let imageSource = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as NSDictionary?)
        try #require(image.width == 3300 && image.height == 2550)
        #expect(image.colorSpace?.model == .monochrome)
        #expect(image.alphaInfo == .none)
        for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            let dpi = try #require(properties[key] as? Double)
            #expect(abs(dpi - 300) < 1)
        }
        let bytes = try #require(image.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(bytes))
        func pixel(_ x: Int, _ y: Int) -> UInt8 { pixels[y * image.bytesPerRow + x] }
        #expect(pixel(0, 0) == 255)
		func sampleColumn(_ position: Double) -> Int {
			Int(((52.5 + 995 * position / Double(count - 1)) * 3).rounded())
		}
		let sampleX = sampleColumn(5)
		let silentX = sampleColumn(Double(count / 2))
		#expect(pixel(sampleX, 1050) == 0)
		#expect((125...131).contains(pixel(sampleX, 850)))
		#expect(pixel(sampleColumn(5.5), 850) == 255)
		#expect(pixel(silentX, 850) == 255)
		#expect(pixel(silentX, 1050) == 0)
        let bottomIsWhite = (1950..<image.height).allSatisfy { row in
            UnsafeBufferPointer(start: pixels.advanced(by: row * image.bytesPerRow), count: image.width)
                .allSatisfy { $0 == 255 }
        }
        #expect(bottomIsWhite)

        await #expect(throws: MediaFileHandlingError.self) {
            try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
                                                   format: .svg, to: source, progress: { _ in })
        }
        #expect(try Data(contentsOf: source) == original)
    }

    private func coordinate(_ attribute: String, in line: XMLElement) throws -> Double {
        let value = try #require(line.attribute(forName: attribute)?.stringValue)
        return try #require(Double(value))
    }

    @MainActor
    @Test func standaloneMixIsSharedByThePlayerAudioExportAndWaveform() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Stereo.wav")
        try writeFixture(to: source, channels: 2)
        let original = AVURLAsset(url: source)
        let model = VideoPlayerViewModel(announcementHandler: { _ in })
        defer { model.closeMedia() }
        let media = MediaSource.native(url: source, asset: original, contentType: .wav, mode: .nativePassthrough,
                                       hasVideo: false, hasAudio: true)
        model.load(url: source, preparedSource: media, initialStandaloneMix: .neutral)
        for _ in 0..<200 where model.isLoadingMedia { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.hasMedia)
        let item = try #require(model.player.currentItem)
        #expect(item.audioMix?.inputParameters.first?.audioTapProcessor != nil)
        model.player.isMuted = true
        model.player.play()
        for _ in 0..<100 where model.player.currentTime().seconds < 0.05 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let beforeAdjustment = model.player.currentTime().seconds
        try #require(beforeAdjustment >= 0.05)
        var mix = StandaloneClipMix.neutral
        mix.track.routing = .right
        mix.masterVolumeDB = -6.020599913
        model.setStandaloneMix(mix, undoManager: nil)
        #expect(model.player.currentItem === item)
        for _ in 0..<100 where model.player.currentTime().seconds < beforeAdjustment + 0.05 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.player.rate > 0 && model.player.currentTime().seconds >= beforeAdjustment + 0.05)
        model.player.pause()

        let marked = range(1.2, 1.8)
        let output = directory.appendingPathComponent("Mixed.wav")
        try await mix.exportAudio(asset: item.asset, range: marked, format: .wav24, to: output, progress: { _ in })
        let decoded = try AVAudioFile(forReading: output)
        #expect(decoded.processingFormat.channelCount == 2)
        #expect(abs(Double(decoded.length) / decoded.processingFormat.sampleRate - 0.6) < 0.001)
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: AVAudioFrameCount(decoded.length)))
        try decoded.read(into: audio)
        let samples = try #require(audio.floatChannelData)
        for channel in 0..<2 {
            let peak = UnsafeBufferPointer(start: samples[channel], count: Int(audio.frameLength)).map(abs).max() ?? 0
            #expect(abs(peak - 0.025) < 0.002)
        }
		let waveform = try await WaveformImageExporter.analyze(asset: item.asset, sourceRanges: [marked], mix: mix,
			options: WaveformImageOptions(height: .audioLevels))
        #expect(abs((waveform.samples.max() ?? 0) - 0.025) < 0.002)
		let fitted = try await WaveformImageExporter.analyze(asset: item.asset, sourceRanges: [marked], mix: mix)
		#expect(fitted.samples.count == 60)
		#expect(fitted.samples.max() == 1)
        var muted = mix
        muted.isMuted = true
        let silent = try await WaveformImageExporter.analyze(asset: item.asset, sourceRanges: [marked], mix: muted)
        #expect(silent.samples.allSatisfy { $0 == 0 })

        var draft = CuttingBoardFile(source: MediaFileReference(originalPath: source.path, bookmarkData: nil))
        model.updateCuttingBoardFile(&draft, effects: [])
        let restored = try JSONDecoder().decode(CuttingBoardFile.self, from: JSONEncoder().encode(draft))
        #expect(restored.audioMix == mix)
        let project = try await model.makeProjectFromCurrentClip()
        #expect(project.tracks.first(where: { $0.kind == .audio })?.mix == mix.track)
        #expect(project.masterVolumeDB == mix.masterVolumeDB)
    }

    @Test func monoStereoPreparationSupportsPanning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Mono.wav")
        try writeFixture(to: source)
        let stereo = try await StandaloneClipMix.stereoAsset(AVURLAsset(url: source))
        let converted = try #require(stereo.file)
        defer { try? FileManager.default.removeItem(at: converted) }
        var mix = StandaloneClipMix.neutral
        mix.track.pan = -1
        let output = directory.appendingPathComponent("Left.wav")
        try await mix.exportAudio(asset: stereo.asset, range: range(1.2, 1.8), format: .wav24, to: output, progress: { _ in })
        let decoded = try AVAudioFile(forReading: output)
        try #require(decoded.processingFormat.channelCount == 2)
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: AVAudioFrameCount(decoded.length)))
        try decoded.read(into: audio)
        let samples = try #require(audio.floatChannelData)
        let left = UnsafeBufferPointer(start: samples[0], count: Int(audio.frameLength))
        let right = UnsafeBufferPointer(start: samples[1], count: Int(audio.frameLength))
        #expect(left.contains { abs($0) > 0.15 })
        #expect(right.allSatisfy { abs($0) < 0.0001 })
    }

    private func writeFixture(to url: URL, channels: AVAudioChannelCount = 1) throws {
        let sampleRate = 48_000
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: channels))
        let audio = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData)
        for amplitude: Float in [0.95, 0.2, 0, 0.85, 0.5, 0.8] {
            for frame in 0..<sampleRate {
                let sample = amplitude * sin(Float(frame % 100) * 2 * .pi / 100)
                samples[0][frame] = sample
                if channels == 2 { samples[1][frame] = sample / 4 }
            }
            try audio.write(from: buffer)
        }
    }
}
