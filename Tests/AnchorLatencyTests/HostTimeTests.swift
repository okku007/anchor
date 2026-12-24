import XCTest
@testable import AnchorLatency

final class HostTimeTests: XCTestCase {

    func testSecondsAndTicksRoundTrip() {
        let ticks = HostTime.ticks(fromSeconds: 1.0)
        let seconds = HostTime.seconds(fromTicks: UInt64(ticks.rounded()))
        XCTAssertEqual(seconds, 1.0, accuracy: 1e-6)
    }

    func testNanosecondsMatchSecondsScaling() {
        let ticks = UInt64(HostTime.ticks(fromSeconds: 0.25).rounded())
        XCTAssertEqual(HostTime.nanoseconds(fromTicks: ticks), 250_000_000, accuracy: 1000)
    }

    func testTicksPerFrameMatchesSampleRate() {
        // 48000 frames must span exactly one second's worth of host ticks.
        let perFrame = HostTime.ticksPerFrame(sampleRate: 48000)
        XCTAssertEqual(perFrame * 48000, HostTime.ticks(fromSeconds: 1.0), accuracy: 1.0)
    }

    func testNowAdvances() {
        let first = HostTime.now()
        // Busy-wait rather than sleep so the test does not depend on scheduler
        // granularity.
        while HostTime.now() == first { }
        XCTAssertGreaterThan(HostTime.now(), first)
    }

    // These tests only confirm warmUp() is harmless and non-destructive to
    // call repeatedly. They cannot observe the property that actually
    // matters — that the one-time-init lock gets paid before the real-time
    // thread ever touches a conversion function — since that is an ordering
    // guarantee about *when* the call happens, not something a unit test can
    // assert on from a single-threaded XCTest run.

    func testWarmUpIsIdempotent() {
        HostTime.warmUp()
        HostTime.warmUp()
        HostTime.warmUp()
    }

    func testConversionsUnaffectedByWarmUp() {
        let before = HostTime.seconds(fromTicks: 1_000_000)
        HostTime.warmUp()
        let after = HostTime.seconds(fromTicks: 1_000_000)
        XCTAssertEqual(before, after, accuracy: 1e-12)
    }
}
