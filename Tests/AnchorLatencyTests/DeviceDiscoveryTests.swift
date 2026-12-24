import XCTest
import CoreAudio
@testable import AnchorLatency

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
        // Distinct values per field so a mis-wired sum (e.g. one field
        // dropped, or safety double-counted in place of stream) cannot
        // coincidentally still add up: 1 + 2 + 4 + 8 = 15 frames at 48 kHz.
        let d = device(rate: 48000, latency: 1, safety: 2, stream: 4, buffer: 8)
        XCTAssertEqual(inputPathSeconds(d), 15.0 / 48000, accuracy: 1e-9)
    }

    func testInputPathSecondsIsZeroForZeroSampleRate() {
        let d = device(rate: 0, latency: 48, safety: 48, stream: 48, buffer: 48)
        XCTAssertEqual(inputPathSeconds(d), 0)
    }

    // MARK: - Sample-rate range expansion

    func testExpandSampleRateRangesKeepsDiscreteRateAsIs() {
        // Discrete rates report minimum == maximum; that single value must
        // survive untouched.
        let ranges = [AudioValueRange(mMinimum: 48000, mMaximum: 48000)]
        XCTAssertEqual(DeviceDiscovery.expandSampleRateRanges(ranges), [48000])
    }

    func testExpandSampleRateRangesExpandsContinuousRangeToContainedStandardRates() {
        // A continuous range (common on aggregate devices) must expand to
        // every standard rate inside it, not collapse to its endpoint —
        // otherwise a device that plainly supports 44100 could be reported
        // as not supporting it.
        let ranges = [AudioValueRange(mMinimum: 44100, mMaximum: 96000)]
        XCTAssertEqual(DeviceDiscovery.expandSampleRateRanges(ranges),
                       [44100, 48000, 88200, 96000])
    }

    func testExpandSampleRateRangesSortsAndDeduplicatesAcrossMultipleRanges() {
        let ranges = [
            AudioValueRange(mMinimum: 44100, mMaximum: 44100),
            AudioValueRange(mMinimum: 16000, mMaximum: 48000),
        ]
        XCTAssertEqual(DeviceDiscovery.expandSampleRateRanges(ranges),
                       [16000, 22050, 24000, 32000, 44100, 48000])
    }

    // MARK: - unreadableProperties

    func testUnreadablePropertiesDefaultsToEmpty() {
        // The brief's four-argument-group init (used by every call site and
        // test predating this field) must keep compiling and must not imply
        // any property was unreadable.
        XCTAssertEqual(device(rate: 48000).unreadableProperties, [])
    }

    // MARK: - deviceExists

    func testDeviceExistsIsFalseForAnInventedID() {
        // 0 is kAudioObjectUnknown; no real device ever carries it.
        XCTAssertFalse(DeviceDiscovery.deviceExists(AudioObjectID(0)))
        XCTAssertFalse(DeviceDiscovery.deviceExists(AudioObjectID(0xFFFF_FFF0)))
    }

    func testDeviceExistsIsTrueForEveryEnumeratedDevice() {
        // Whatever this machine has, the enumerator and the existence check must
        // agree — otherwise recovery either never fires or fires constantly.
        for device in DeviceDiscovery.all() {
            XCTAssertTrue(DeviceDiscovery.deviceExists(device.id), "\(device.name)")
        }
    }
}
