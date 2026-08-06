import XCTest
import CoreAudio
@testable import XM5Latency

final class DeviceDiscoveryTests: XCTestCase {

    private func device(rate: Double,
                        inputChannels: Int = 0,
                        outputChannels: Int = 2,
                        latency: UInt32 = 0,
                        safety: UInt32 = 0,
                        stream: UInt32 = 0,
                        buffer: UInt32 = 0) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: 1, uid: "test-uid", name: "Test Device",
            inputChannels: inputChannels, outputChannels: outputChannels,
            nominalSampleRate: rate, availableSampleRates: [rate],
            latencyFrames: latency, safetyOffsetFrames: safety,
            streamLatencyFrames: stream, bufferFrameSize: buffer
        )
    }

    func testNormalA2DPDevicePassesTheGuard() {
        XCTAssertEqual(checkHFP(device(rate: 48000)), .ok)
        XCTAssertEqual(checkHFP(device(rate: 44100)), .ok)
    }

    func testTelephonyRateIsRejected() {
        // HFP collapses the link to 8 or 16 kHz. Measuring through it would
        // produce a meaningless number, so this must abort rather than warn.
        XCTAssertEqual(checkHFP(device(rate: 8000)), .telephonyRate(8000))
        XCTAssertEqual(checkHFP(device(rate: 16000)), .telephonyRate(16000))
    }

    func testExposedMicrophoneIsRejected() {
        XCTAssertEqual(checkHFP(device(rate: 48000, inputChannels: 1)),
                       .microphoneExposed)
    }

    func testTelephonyRateTakesPrecedenceOverMicrophone() {
        // Both conditions true: report the rate, because it is the definitive
        // symptom and the more useful message.
        XCTAssertEqual(checkHFP(device(rate: 8000, inputChannels: 1)),
                       .telephonyRate(8000))
    }

    func testSelectSampleRatePrefersExactMatch() {
        XCTAssertEqual(selectSampleRate(available: [44100, 48000, 96000],
                                        preferred: 48000), 48000)
    }

    func testSelectSampleRateFallsBackToHighestAvailable() {
        // If 48 kHz is unavailable the spec's no-resampling assumption is
        // already broken; pick the highest rate and let the report say so.
        XCTAssertEqual(selectSampleRate(available: [16000, 44100],
                                        preferred: 48000), 44100)
    }

    func testSelectSampleRateReturnsNilWhenNothingIsAvailable() {
        XCTAssertNil(selectSampleRate(available: [], preferred: 48000))
    }

    func testInputPathSecondsSumsAllFourComponents() {
        // 48 + 48 + 48 + 48 = 192 frames at 48 kHz = 4 ms exactly.
        let d = device(rate: 48000, latency: 48, safety: 48, stream: 48, buffer: 48)
        XCTAssertEqual(inputPathSeconds(d), 0.004, accuracy: 1e-9)
    }

    func testInputPathSecondsIsZeroForZeroSampleRate() {
        let d = device(rate: 0, latency: 48, safety: 48, stream: 48, buffer: 48)
        XCTAssertEqual(inputPathSeconds(d), 0)
    }
}
