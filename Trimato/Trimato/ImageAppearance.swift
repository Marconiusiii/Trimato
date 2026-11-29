import CoreImage
import Foundation

nonisolated enum ImagePosition: String, Codable, CaseIterable, Sendable {
    case topLeft = "Top Left", top = "Top Center", topRight = "Top Right", left = "Center Left", center = "Center", right = "Center Right", bottomLeft = "Bottom Left", bottom = "Bottom Center", bottomRight = "Bottom Right"
    var x: Double { [.topLeft, .left, .bottomLeft].contains(self) ? -1 : [.topRight, .right, .bottomRight].contains(self) ? 1 : 0 }
    var y: Double { [.topLeft, .top, .topRight].contains(self) ? 1 : [.bottomLeft, .bottom, .bottomRight].contains(self) ? -1 : 0 }
}
nonisolated struct ImageBackgroundColor: Codable, Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
    static let black = Self(red: 0, green: 0, blue: 0)
    var isValid: Bool { [red, green, blue].allSatisfy { (0...1).contains($0) } }
    var ci: CIColor { CIColor(red: red, green: green, blue: blue) }
}

nonisolated struct ImageAppearance: Codable, Hashable, Sendable {
	enum ImageSizing: String, Codable, CaseIterable, Sendable {
		case original = "Original Size", fit = "Fit", fill = "Fill"
	}
	var imageSizing: ImageSizing?
	var imageTransparent: Bool?
	var imageBackground: ImageBackgroundColor?
	var rotation: Double?
	var flippedHorizontally: Bool?
	enum Blend: String, Codable, CaseIterable, Sendable {
		case normal = "Normal", multiply = "Multiply", screen = "Screen", overlay = "Overlay", add = "Add", subtract = "Subtract"
		var filter: String { switch self { case .normal: "CISourceOverCompositing"; case .multiply: "CIMultiplyBlendMode"; case .screen: "CIScreenBlendMode"; case .overlay: "CIOverlayBlendMode"; case .add: "CIAdditionCompositing"; case .subtract: "CISubtractBlendMode" } }
	}
	var opacity = 100.0
	var scale = 100.0
	var horizontal = 0.0
	var vertical = 0.0
	var position = ImagePosition.center
	var blend = Blend.normal
	var isValid: Bool { (0...100).contains(opacity) && (0...400).contains(scale) && (-180...180).contains(rotation ?? 0) && horizontal.isFinite && vertical.isFinite && (imageBackground?.isValid ?? true) }

	private func baseSize(_ size: CGSize, frame: CGSize, still: Bool) -> CGSize {
		guard still else { return frame }
		let factor: CGFloat = switch imageSizing ?? .fit {
		case .original: 1
		case .fit: min(frame.width / size.width, frame.height / size.height)
		case .fill: max(frame.width / size.width, frame.height / size.height)
		}
		return CGSize(width: size.width * factor, height: size.height * factor)
	}

	private func rotatedSize(_ size: CGSize) -> CGSize {
		let angle = (rotation ?? 0) * .pi / 180
		let c = abs(cos(angle)), s = abs(sin(angle))
		return CGSize(width: size.width * c + size.height * s, height: size.width * s + size.height * c)
	}

	// Position establishes the center at 100% scale. Scaling retains that origin.
	private func origin(length: Double, base: Double, alignment: Double) -> Double {
		(length - base) * (alignment + 1) / 2 + base / 2
	}

	private func travel(_ offset: Double, center: Double, half: Double, length: Double) -> Double {
		offset / 100 * max(1, offset < 0 ? center + half : length - center + half)
	}

	func positionedRect(imageSize: CGSize, frame: CGRect, still: Bool) -> CGRect {
		let base = rotatedSize(baseSize(imageSize, frame: frame.size, still: still))
		let width = base.width * scale / 100
		let height = base.height * scale / 100
		let cx = origin(length: frame.width, base: base.width, alignment: position.x)
		let cy = origin(length: frame.height, base: base.height, alignment: position.y)
		let x = frame.minX + cx - width / 2 + travel(horizontal, center: cx, half: width / 2, length: frame.width)
		let y = frame.minY + cy - height / 2 + travel(-vertical, center: cy, half: height / 2, length: frame.height)
		return CGRect(x: x, y: y, width: width, height: height)
	}

	mutating func setScale(_ next: Double, imageSize: CGSize, frame: CGRect, still: Bool) {
		let previous = positionedRect(imageSize: imageSize, frame: frame, still: still)
		scale = next
		preserveCenter(previous, imageSize: imageSize, frame: frame, still: still)
	}

	mutating func setRotation(_ next: Double, imageSize: CGSize, frame: CGRect) {
		let previous = positionedRect(imageSize: imageSize, frame: frame, still: true)
		rotation = next
		preserveCenter(previous, imageSize: imageSize, frame: frame, still: true)
	}

	private mutating func preserveCenter(_ previous: CGRect, imageSize: CGSize, frame: CGRect, still: Bool) {
		guard previous.midX.isFinite, previous.midY.isFinite else { return }
		let base = rotatedSize(baseSize(imageSize, frame: frame.size, still: still))
		let cx = origin(length: frame.width, base: base.width, alignment: position.x)
		let cy = origin(length: frame.height, base: base.height, alignment: position.y)
		let dx = previous.midX - frame.minX - cx
		let dy = previous.midY - frame.minY - cy
		let newHorizontal = dx / max(1, dx < 0 ? cx + base.width * scale / 200 : frame.width - cx + base.width * scale / 200) * 100
		let newVertical = -dy / max(1, dy < 0 ? cy + base.height * scale / 200 : frame.height - cy + base.height * scale / 200) * 100
		if newHorizontal.isFinite { horizontal = newHorizontal }
		if newVertical.isFinite { vertical = newVertical }
	}

	mutating func migrateLegacyPosition(imageSize: CGSize, frame: CGSize, still: Bool) {
		let base = baseSize(imageSize, frame: frame, still: still)
		func converted(_ offset: Double, length: Double, base: Double, alignment: Double) -> Double {
			let extent = base * scale / 100
			let center = origin(length: length, base: base, alignment: alignment)
			let oldCenter = (length - extent) * (alignment + 1) / 2 + extent / 2 + offset / 100 * length
			let delta = oldCenter - center
			return delta / max(1, delta < 0 ? center + extent / 2 : length - center + extent / 2) * 100
		}
		horizontal = converted(horizontal, length: frame.width, base: base.width, alignment: position.x)
		vertical = -converted(vertical, length: frame.height, base: base.height, alignment: position.y)
	}

	private func positioned(_ image: CIImage, rect: CGRect, still: Bool) -> CIImage {
		let clear = CIImage(color: .clear).cropped(to: rect)
		guard scale > 0 else { return clear }
		let target = positionedRect(imageSize: image.extent.size, frame: rect, still: still)
		// Offscreen or unrepresentably distant images require no transform or allocation.
		guard target.origin.x.isFinite, target.origin.y.isFinite, target.intersects(rect) else { return clear }
		let base = baseSize(image.extent.size, frame: rect.size, still: still)
		let sx = base.width * scale / 100 / image.extent.width
		let sy = base.height * scale / 100 / image.extent.height
		let transform = CGAffineTransform(translationX: -image.extent.midX, y: -image.extent.midY)
			.concatenating(.init(scaleX: flippedHorizontally == true ? -sx : sx, y: sy))
			.concatenating(.init(rotationAngle: -(rotation ?? 0) * .pi / 180))
			.concatenating(.init(translationX: target.midX, y: target.midY))
		return image.transformed(by: transform).cropped(to: rect)
	}

	func apply(_ image: CIImage, rect: CGRect) -> CIImage {
		positioned(image, rect: rect, still: false)
			.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity / 100)])
	}

	func applyStill(_ image: CIImage, rect: CGRect) -> CIImage {
		let image = positioned(image, rect: rect, still: true)
		let result = imageTransparent == false
			? image.composited(over: CIImage(color: (imageBackground ?? .black).ci).cropped(to: rect)) : image
		return result.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity / 100)]).cropped(to: rect)
	}
}
