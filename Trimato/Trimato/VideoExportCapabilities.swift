import AVFoundation

nonisolated enum VideoExportCapabilities {
	static let resolutions = [2160, 1440, 1080, 720, 480]
	static let rates: [Double] = [24000.0/1001, 24, 25, 30000.0/1001, 30, 50, 60000.0/1001, 60, 120000.0/1001, 120, 240]
	static let bitRates = [0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4, 5, 6, 8, 10, 12, 15, 16, 20, 25, 30, 35, 40, 45, 50, 60, 75, 80, 100, 120, 150, 200, 250, 300, 400, 500].map { Int($0 * 1_000_000) }

	static func supports(_ format: ExportFormat, size: CGSize, fps: Double) -> Bool {
		guard size.width >= 2, size.height >= 2, max(size.width, size.height) <= 8192,
			fps.isFinite, fps > 0, fps <= 240 else { return false }
		if format.isProRes { return true }
		let pixels = size.width * size.height
		// Check level limits before trying the encoder. Actual device
		// availability is checked again at writer creation.
		if format.isHEVC { return pixels <= 35_651_584 && pixels * fps <= 4_278_190_080 }
		return max(size.width, size.height) <= 4096 && pixels <= 9_437_184 && pixels * fps <= 530_841_600
	}
}
