import XCTest
@testable import AnchorLatency

/// Which control to write is a per-device answer, not a constant. The XM5 exposes no
/// element 0 for volume at all, so code that hardcodes it works on the built-in
/// speakers and on BlackHole and fails silently on the one device this app is for.
final class VolumeControlResolutionTests: XCTestCase {

    func testTheBudsResolveToVirtualMain() {
        // Measured 2026-09-02 on WF-1000XM5: no master, 'vmvc' present, channels 1
        // and 2 settable. One write, both ears, balance preserved.
        XCTAssertEqual(resolveVolumeControl(hasMasterScalar: false,
                                            hasVirtualMain: true,
                                            settableChannels: [1, 2]),
                       .virtualMain)
    }

    func testAMasterControlWinsWhenThereIsOne() {
        // BlackHole and the built-in speakers. The real control beats the synthesized.
        XCTAssertEqual(resolveVolumeControl(hasMasterScalar: true,
                                            hasVirtualMain: true,
                                            settableChannels: []),
                       .master)
    }

    func testPerChannelIsTheFallback() {
        XCTAssertEqual(resolveVolumeControl(hasMasterScalar: false,
                                            hasVirtualMain: false,
                                            settableChannels: [1, 2]),
                       .channels([1, 2]))
    }

    func testADeviceWithNoVolumeControlIsUnsupported() {
        // Not an error. The slider disables itself and says why.
        XCTAssertEqual(resolveVolumeControl(hasMasterScalar: false,
                                            hasVirtualMain: false,
                                            settableChannels: []),
                       .unsupported)
    }
}

final class ClampVolumeTests: XCTestCase {

    func testAValueInRangePassesThrough() {
        XCTAssertEqual(clampVolume(0.5), 0.5, accuracy: 0.0001)
    }

    func testOutOfRangeValuesAreClamped() {
        XCTAssertEqual(clampVolume(-0.5), 0)
        XCTAssertEqual(clampVolume(1.5), 1)
    }

    func testNaNBecomesZeroRatherThanReachingTheHAL() {
        // A NaN handed to AudioObjectSetPropertyData is undefined behaviour on a
        // device the user is wearing.
        XCTAssertEqual(clampVolume(.nan), 0)
    }
}

/// A SwiftUI slider emits a change per view update, and every write to the buds is an
/// AVRCP command over Bluetooth. Writing at drag rate lags behind the finger at best
/// and saturates the link at worst.
final class VolumeWriteThrottleTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testABurstCollapsesToOneWriteOfTheNewestValue() {
        var throttle = VolumeWriteThrottle(minInterval: 0.08)
        throttle.request(0.1)
        throttle.request(0.2)
        throttle.request(0.3)
        XCTAssertEqual(throttle.flush(now: start), 0.3)
    }

    func testNothingPendingWritesNothing() {
        var throttle = VolumeWriteThrottle(minInterval: 0.08)
        XCTAssertNil(throttle.flush(now: start))
    }

    func testASecondFlushInsideTheIntervalIsHeldBack() {
        var throttle = VolumeWriteThrottle(minInterval: 0.08)
        throttle.request(0.3)
        XCTAssertEqual(throttle.flush(now: start), 0.3)
        throttle.request(0.4)
        XCTAssertNil(throttle.flush(now: start.addingTimeInterval(0.04)))
    }

    func testTheFinalValueIsNeverDropped() {
        // The bug this exists to prevent: a drag that ends between ticks leaving the
        // buds one step away from where the finger let go. The held-back value stays
        // pending and lands on the next flush past the interval.
        var throttle = VolumeWriteThrottle(minInterval: 0.08)
        throttle.request(0.3)
        _ = throttle.flush(now: start)
        throttle.request(0.4)
        XCTAssertNil(throttle.flush(now: start.addingTimeInterval(0.04)))
        XCTAssertEqual(throttle.flush(now: start.addingTimeInterval(0.09)), 0.4)
    }

    func testAFlushedValueIsNotWrittenTwice() {
        var throttle = VolumeWriteThrottle(minInterval: 0.08)
        throttle.request(0.3)
        XCTAssertEqual(throttle.flush(now: start), 0.3)
        XCTAssertNil(throttle.flush(now: start.addingTimeInterval(1)))
    }
}
