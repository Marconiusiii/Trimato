import Testing
@testable import TrimatoMediaSupport

struct MixerValueTests {
	@Test func mixerValuesDescribeUnitsAndDirection() {
		#expect(MixerValue.decibels(-6) == "-6.0 dB")
		#expect(MixerValue.position(0) == "Center")
		#expect(MixerValue.position(-0.25) == "25 percent left")
		#expect(MixerValue.position(0.5) == "50 percent right")
		#expect(MixerValue.width(0) == "Mono")
		#expect(MixerValue.width(1) == "Original")
		#expect(MixerValue.width(1.5) == "150 percent")
	}
}
