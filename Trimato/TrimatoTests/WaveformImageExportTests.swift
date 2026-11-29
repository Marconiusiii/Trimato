import AVFoundation
import Foundation
import ImageIO
import Testing
@testable import Trimato

struct WaveformImageExportTests {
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

    @Test func realAudioExportsMatchingVectorAndGrayscaleArtwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Fixture.wav")
        try writeFixture(to: source)
        let original = try Data(contentsOf: source)
        let selected = [range(1.5, 3), range(4, 4.5)]
        let asset = AVURLAsset(url: source)
        let waveform = try await WaveformImageExporter.analyze(asset: asset, sourceRanges: selected)
        #expect(abs(waveform.duration - 2) < 0.001)
        #expect((0.37...0.43).contains(waveform.samples[10]))
        #expect(waveform.samples[55] == 0)
        #expect(waveform.samples[105] > 0.98)

        let svg = directory.appendingPathComponent("Waveform.svg")
        try Data("old image".utf8).write(to: svg)
        try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
                                               format: .svg, to: svg, progress: { _ in })
        let xml = try XMLDocument(contentsOf: svg)
        let root = try #require(xml.rootElement())
        #expect(root.name == "svg")
        #expect(root.attribute(forName: "width")?.stringValue == "7in")
        #expect(root.attribute(forName: "height")?.stringValue == "2in")
        #expect(root.elements(forName: "title").first?.stringValue == "Audio waveform")
        #expect(root.elements(forName: "desc").first?.stringValue?.isEmpty == false)
        let style = try #require(root.elements(forName: "style").first?.stringValue)
        #expect(style.contains(".waveform {\n      fill: none;\n      stroke: gray;\n      stroke-width: 3.6;"))
        #expect(style.contains(".centerline {\n      stroke: black;\n      stroke-width: 3.6;"))
        let graphics = (root.children ?? []).compactMap { $0 as? XMLElement }
            .filter { ["rect", "polygon", "line"].contains($0.name ?? "") }
        #expect(graphics.compactMap { $0.attribute(forName: "id")?.stringValue } ==
                ["background", "waveform-outline", "centerline"])
        let background = try #require(graphics.first(where: { $0.name == "rect" }))
        let outline = try #require(graphics.first(where: { $0.name == "polygon" }))
        let centerline = try #require(graphics.first(where: { $0.name == "line" }))
        #expect(background.attribute(forName: "fill")?.stringValue == "white")
        #expect(outline.attribute(forName: "class")?.stringValue == "waveform")
        #expect(centerline.attribute(forName: "class")?.stringValue == "centerline")
        let svgSource = try String(contentsOf: svg, encoding: .utf8)
        let points = try #require(svgSource.components(separatedBy: "points=\"\n").dropFirst().first)
        let pointLines = points.prefix(while: { $0 != "\"" }).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(pointLines.count == waveform.samples.count * 2)
        #expect(pointLines.allSatisfy { line in
            let coordinates = line.trimmingCharacters(in: .whitespaces).split(separator: ",", omittingEmptySubsequences: false)
            return coordinates.count == 2 && coordinates.allSatisfy { Double($0) != nil }
        })

        let png = directory.appendingPathComponent("Waveform.png")
        try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
                                               format: .png, to: png, progress: { _ in })
        let imageSource = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as NSDictionary?)
        #expect(image.width == 2100 && image.height == 600)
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
        #expect(pixel(250, 300) == 0)
        #expect((125...131).contains(pixel(250, 200)))
        #expect(pixel(1000, 300) == 0)

        await #expect(throws: MediaFileHandlingError.self) {
            try await WaveformImageExporter.export(asset: asset, sourceRanges: selected, protecting: source,
                                                   format: .svg, to: source, progress: { _ in })
        }
        #expect(try Data(contentsOf: source) == original)
    }

    private func writeFixture(to url: URL) throws {
        let sampleRate = 48_000
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1))
        let audio = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData?[0])
        for amplitude: Float in [0.95, 0.2, 0, 0.85, 0.5, 0.8] {
            for frame in 0..<sampleRate {
                samples[frame] = amplitude * sin(Float(frame % 100) * 2 * .pi / 100)
            }
            try audio.write(from: buffer)
        }
    }
}
