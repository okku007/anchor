import XCTest
@testable import XM5Latency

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
}
