import AVFoundation
import CoreImage

nonisolated final class ImageBlendInstruction: AVMutableVideoCompositionInstruction, @unchecked Sendable {
	var straightAlphaSource = false
	var outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    var blends: [CMPersistentTrackID: [(CMTimeRange, ImageAppearance.Blend)]] = [:]
    static func wrapping(_ source: AVVideoCompositionInstruction,
                         blends: [CMPersistentTrackID: [(CMTimeRange, ImageAppearance.Blend)]]) -> ImageBlendInstruction {
        let result = ImageBlendInstruction()
        result.timeRange = source.timeRange
        result.layerInstructions = source.layerInstructions
        result.backgroundColor = source.backgroundColor
        result.enablePostProcessing = source.enablePostProcessing
        result.blends = blends
        return result
    }
}

/// AVFoundation supplies frames and timed native layer instructions. Core Image
/// adds the same blend operations used by the iOS image editor.
nonisolated final class ImageBlendCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Trimato.image-compositing")
    private let context = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh, .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!])
    var sourcePixelBufferAttributes: [String: any Sendable]? { [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf]] }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf] }
    var supportsWideColorSourceFrames: Bool { true }
    var supportsHDRSourceFrames: Bool { true }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) { }
    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            autoreleasepool {
                guard let instruction = request.videoCompositionInstruction as? AVVideoCompositionInstruction,
                      let output = request.renderContext.newPixelBuffer() else {
                    request.finish(with: MediaSourceError.unreadable("Could not render the image blend.")); return
                }
                let rect = CGRect(origin: .zero, size: request.renderContext.size)
                var result = CIImage(color: CIColor(cgColor: instruction.backgroundColor ?? CGColor(gray: 0, alpha: 1))).cropped(to: rect)
                for layer in instruction.layerInstructions.reversed() {
                    guard let buffer = request.sourceFrame(byTrackID: layer.trackID) else { continue }
                    // Native composition interprets the generated ProRes pixels as
                    // premultiplied alpha. Undo Core Image's extra multiplication.
					var frame = CIImage(cvPixelBuffer: buffer)
					if (instruction as? ImageBlendInstruction)?.straightAlphaSource != true {
						frame = frame.unpremultiplyingAlpha()
					}
                    var range = CMTimeRange.zero
                    var start = CGAffineTransform.identity, end = CGAffineTransform.identity
                    if layer.getTransformRamp(for: request.compositionTime, start: &start, end: &end, timeRange: &range) {
                        let f = fraction(request.compositionTime, range)
                        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * f }
                        frame = frame.transformed(by: CGAffineTransform(a: lerp(start.a,end.a), b: lerp(start.b,end.b), c: lerp(start.c,end.c), d: lerp(start.d,end.d), tx: lerp(start.tx,end.tx), ty: lerp(start.ty,end.ty)))
                    }
                    var first: Float = 1, last: Float = 1
                    if layer.getOpacityRamp(for: request.compositionTime, startOpacity: &first, endOpacity: &last, timeRange: &range) {
                        let opacity = first + (last - first) * Float(fraction(request.compositionTime, range))
                        frame = frame.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity))])
                    }
                    var crop = CGRect.zero, cropEnd = CGRect.zero
                    if layer.getCropRectangleRamp(for: request.compositionTime, startCropRectangle: &crop, endCropRectangle: &cropEnd, timeRange: &range) {
                        let f = fraction(request.compositionTime, range)
                        frame = frame.cropped(to: CGRect(x: crop.minX + (cropEnd.minX-crop.minX)*f, y: crop.minY + (cropEnd.minY-crop.minY)*f,
                            width: crop.width + (cropEnd.width-crop.width)*f, height: crop.height + (cropEnd.height-crop.height)*f))
                    }
                    let blend = (instruction as? ImageBlendInstruction)?.blends[layer.trackID]?.first(where: { CMTimeRangeContainsTime($0.0, time: request.compositionTime) })?.1 ?? .normal
                    result = frame.applyingFilter(blend.filter, parameters: [kCIInputBackgroundImageKey: result]).cropped(to: rect)
                }
                context.render(result, to: output, bounds: rect, colorSpace: (instruction as? ImageBlendInstruction)?.outputColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
                request.finish(withComposedVideoFrame: output)
            }
        }
    }
    private func fraction(_ time: CMTime, _ range: CMTimeRange) -> CGFloat {
        guard range.duration.isNumeric, range.duration > .zero else { return 0 }
        return CGFloat(min(max((time - range.start).seconds / range.duration.seconds, 0), 1))
    }
    func cancelAllPendingVideoCompositionRequests() { queue.sync { } }
}
