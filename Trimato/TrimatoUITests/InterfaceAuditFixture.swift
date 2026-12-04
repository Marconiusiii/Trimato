import AppKit
import AVFoundation
import CoreVideo

enum InterfaceAuditFixture {
    private static let seconds = 2

    @MainActor
    static func make(in root: URL, portrait: Bool) async throws -> URL {
        let package = root.appendingPathComponent("Layout Audit.trimato", isDirectory: true)
        let contents = package.appendingPathComponent("Audit Media", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let landscape = contents.appendingPathComponent("Landscape.mov")
        let upright = contents.appendingPathComponent("Portrait.mov")
        let audio = contents.appendingPathComponent("Tone.wav")
        let image = contents.appendingPathComponent("Still.png")
        try await writeVideo(landscape, width: 320, height: 180)
        try await writeVideo(upright, width: 180, height: 320)
        try writeAudio(audio)
        try writeImage(image)

        let video = media(portrait ? upright : landscape, width: portrait ? 180 : 320,
                          height: portrait ? 320 : 180)
        let alternate = media(portrait ? landscape : upright, width: portrait ? 320 : 180,
                              height: portrait ? 180 : 320)
        let tone = media(audio, hasAudio: true)
        var still = media(image, width: 320, height: 180)
        still["image"] = ["opacity": 100, "scale": 100, "horizontal": 0, "vertical": 0,
                          "position": "Center", "blend": "Normal"]
        let manifest: [String: Any] = [
            "name": "Layout Audit",
            "format": ["mode": "custom", "width": portrait ? 180 : 320,
                       "height": portrait ? 320 : 180, "frameRate": 24],
            "media": [video, alternate, tone, still],
            "tracks": [
                track("Primary Video", kind: "video", role: "primaryVideo", clips: [clip(video)]),
                track("Primary Audio", kind: "audio", role: "primaryAudio", clips: [clip(tone)]),
                track("Captions", kind: "captions", role: "additional").merging([
                    "captionCues": [["id": UUID().uuidString, "start": time(0),
                                     "end": time(1), "text": "Test caption"]]
                ]) { _, new in new },
                track("Markers", kind: "markers", role: "additional").merging([
                    "markers": [["id": UUID().uuidString, "index": 1, "time": time(1),
                                 "title": "Test marker", "type": "Marker"]]
                ]) { _, new in new }
            ]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: package.appendingPathComponent("project.json"))
        return package
    }

    private static func time(_ seconds: Int) -> [String: Int] {
        ["timescale": 24, "value": seconds * 24]
    }

    private static func segment() -> [String: Any] {
        ["id": UUID().uuidString, "sourceRange": ["start": time(0), "duration": time(seconds)]]
    }

    private static func media(_ url: URL, width: Int? = nil, height: Int? = nil,
                              hasAudio: Bool = false) -> [String: Any] {
        var asset: [String: Any] = ["id": UUID().uuidString, "name": url.deletingPathExtension().lastPathComponent,
            "originalPath": url.path, "duration": time(seconds),
            "sourceEdit": [segment()], "hasAudio": hasAudio, "playbackMode": "nativePassthrough"]
        asset["naturalWidth"] = width
        asset["naturalHeight"] = height
        if width != nil { asset["frameRate"] = 24 }
        return asset
    }

    private static func clip(_ asset: [String: Any]) -> [String: Any] {
        ["id": UUID().uuidString, "assetID": asset["id"]!, "name": asset["name"]!,
         "timelineStart": time(0), "segments": [segment()]]
    }

    private static func track(_ name: String, kind: String, role: String,
                              clips: [[String: Any]] = []) -> [String: Any] {
        ["id": UUID().uuidString, "name": name, "kind": kind, "role": role, "clips": clips]
    }

    private static func writeAudio(_ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let frames = AVAudioFrameCount(24_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            buffer.floatChannelData?[0][index] = 0.06 * sin(Float(index) * 2 * .pi * 440 / 24_000)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private static func writeImage(_ url: URL) throws {
        let image = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    @MainActor
    private static func writeVideo(_ url: URL, width: Int, height: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
        for frame in 0..<(24 * seconds) {
            let deadline = ContinuousClock.now + .seconds(3)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let pixels = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt32.self) {
                let stride = CVPixelBufferGetBytesPerRow(pixelBuffer) / MemoryLayout<UInt32>.stride
                for row in 0..<height {
                    for column in 0..<width {
                        pixels[row * stride + column] = (column + frame) % width < width / 2 ? 0xFF136D72 : 0xFFC34729
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            guard adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 24)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
