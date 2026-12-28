import AppKit
import SwiftUI
import Testing
@testable import Trimato

struct MixerLayoutTests {
	@Test @MainActor func nativeTrackSlidersHaveBoundedLayout() {
		let start = Date()
		let host = NSHostingView(rootView: VStack {
			AudioValueSlider(label: "Volume", value: .constant(-6), range: -60...12, step: 0.5,
				unit: "dB", identifier: "test.volume", spokenValue: MixerValue.decibels)
			AudioValueSlider(label: "Pan", value: .constant(-0.25), range: -1...1, step: 0.01,
				unit: "", identifier: "test.pan", percentRatio: true, spokenValue: MixerValue.position)
			AudioValueSlider(label: "Stereo balance", value: .constant(0.25), range: -1...1, step: 0.01,
				unit: "", identifier: "test.balance", percentRatio: true, spokenValue: MixerValue.position)
			AudioValueSlider(label: "Stereo width", value: .constant(1), range: 0...2, step: 0.01,
				unit: "", identifier: "test.width", percentRatio: true, spokenValue: MixerValue.width)
		}.frame(width: 720))
		host.frame = NSRect(x: 0, y: 0, width: 720, height: 160)
		let size = host.fittingSize
		host.layoutSubtreeIfNeeded()
		#expect(size.width == 720 && size.height > 0 && size.height < 200)
		#expect(Date().timeIntervalSince(start) < 1)
	}
}
