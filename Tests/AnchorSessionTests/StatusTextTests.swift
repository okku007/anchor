import XCTest
@testable import AnchorSession
import AnchorTracking

/// A bare `disconnected` with no explanation is what sent the owner debugging our
/// code for an hour on 10 Aug when the buds simply were not advertising the sensor.
/// Every state gets a sentence.
final class StatusTextTests: XCTestCase {

    private func snapshot(_ build: (inout SessionSnapshot) -> Void) -> SessionSnapshot {
        var s = SessionSnapshot()
        s.engineRunning = true
        build(&s)
        return s
    }

    func testTrackingShowsTheRate() {
        let s = snapshot { $0.tracking = .tracking; $0.reportsPerSecond = 24.9 }
        XCTAssertEqual(statusText(for: s), "Tracking · 24.9 Hz")
    }

    func testStoppedEngineOutranksEverythingElse() {
        // Nothing else matters if no audio is flowing.
        let s = snapshot { $0.engineRunning = false; $0.tracking = .tracking }
        XCTAssertEqual(statusText(for: s), "Off")
    }

    func testIdleSensorIsNotAnError() {
        let s = snapshot { $0.tracking = .stalled }
        XCTAssertEqual(statusText(for: s), "Buds not being worn")
    }

    func testRemovedSensorSaysWhatIsMissing() {
        let s = snapshot { $0.tracking = .removed }
        XCTAssertEqual(statusText(for: s), "Head tracker disconnected")
    }

    func testSearchingSaysItIsLooking() {
        let s = snapshot { $0.tracking = .searching }
        XCTAssertEqual(statusText(for: s), "Looking for the head tracker")
    }

    func testKeyboardSourceIsCalledOutSoItIsNeverMistakenForTracking() {
        let s = snapshot { $0.source = .keyboard; $0.tracking = .tracking }
        XCTAssertEqual(statusText(for: s), "Keyboard control")
    }

    func testCalibrationShowsRemainingSeconds() {
        let s = snapshot { $0.tracking = .tracking; $0.calibratingSecondsRemaining = 5.4 }
        XCTAssertEqual(statusText(for: s), "Calibrating · 5s left")
    }

    func testEveryTrackingStateHasASentence() {
        for tracking: TrackingState in [.tracking, .stalled, .removed, .searching] {
            let s = snapshot { $0.tracking = tracking }
            XCTAssertFalse(statusText(for: s).isEmpty, "\(tracking) has no sentence")
        }
    }
}

/// Volume as the user reads it. A raw float on a readout is noise.
final class VolumePercentTests: XCTestCase {

    func testAWholeValueReadsAsAWholePercentage() {
        XCTAssertEqual(volumePercent(1.0), "100%")
        XCTAssertEqual(volumePercent(0), "0%")
    }

    func testFloatingPointNoiseIsRoundedAway() {
        XCTAssertEqual(volumePercent(0.6000000000000001), "60%")
        XCTAssertEqual(volumePercent(0.755), "76%")
    }

    func testOutOfRangeValuesAreClampedRatherThanShown() {
        XCTAssertEqual(volumePercent(1.4), "100%")
        XCTAssertEqual(volumePercent(-0.2), "0%")
    }
}
