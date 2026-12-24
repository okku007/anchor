import XCTest
@testable import AnchorTracking
import AnchorRender

final class TrackingSessionTests: XCTestCase {

    private func report(z: Float, resetCounter: UInt8 = 3) -> HeadTrackerReport {
        HeadTrackerReport(vx: 0, vy: 0, vz: z, resetCounter: resetCounter)
    }

    func testStartsSearching() {
        let session = TrackingSession()
        XCTAssertEqual(session.state, .searching)
    }

    func testFirstReportCapturesTheReferenceAndReadsAsNoRotation() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)

        // The user was facing 30 degrees off when the sensor connected. That pose
        // becomes "forward", so the very first corrected orientation is identity.
        let (q, _) = session.received(report(z: 0.5), at: 1.0)
        XCTAssertEqual(q.w, 1, accuracy: 1e-5)
        XCTAssertEqual(q.z, 0, accuracy: 1e-5)
        XCTAssertEqual(session.state, .tracking)
    }

    func testSubsequentReportsAreRelativeToTheReference() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0.5), at: 1.0)

        let (q, _) = session.received(report(z: 1.0), at: 1.04)
        XCTAssertGreaterThan(abs(q.z), 1e-3, "a changed pose must produce a rotation")
    }

    func testStallAfterOnePointFiveSecondsRequestsRearm() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0), at: 1.0)

        XCTAssertEqual(session.tick(at: 2.0), .none, "still within the stall window")
        let action = session.tick(at: 3.0)
        XCTAssertEqual(session.state, .stalled)
        guard case .announce(let message) = action else {
            return XCTFail("expected an announcement, got \(action)")
        }
        XCTAssertTrue(message.contains("idle"), "message was: \(message)")
    }

    func testStalledTickRequestsRearmWithoutRepeatingTheAnnouncement() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0), at: 1.0)
        _ = session.tick(at: 3.0)                    // announces once

        XCTAssertEqual(session.tick(at: 5.0), .rearm,
                       "a continuing stall re-arms quietly rather than repeating itself")
    }

    /// Buds out of the ears and back in must not look like a failure — §2.6 says the
    /// stream stopping is expected behaviour.
    func testRecoveryFromStallAnnouncesResumptionOnce() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0), at: 1.0)
        _ = session.tick(at: 3.0)

        let (_, action) = session.received(report(z: 0), at: 4.0)
        XCTAssertEqual(session.state, .tracking)
        guard case .announce(let message) = action else {
            return XCTFail("expected a resumption announcement, got \(action)")
        }
        XCTAssertTrue(message.contains("resumed"), "message was: \(message)")

        let (_, quiet) = session.received(report(z: 0), at: 4.04)
        XCTAssertEqual(quiet, .none, "steady tracking must not announce every report")
    }

    func testRemovalResetsTheReferenceButKeepsTheCorrection() {
        var session = TrackingSession()
        // A rotation VECTOR of 0.1 rad about y, so the quaternion's y component is
        // sin(0.05), not 0.1 — compare against the value that went in.
        let calibration = quaternionFromAxisAngle(0, 0.1, 0)
        session.correction = calibration
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0.5), at: 1.0)

        let action = session.deviceRemoved(at: 2.0)
        XCTAssertEqual(session.state, .removed)
        guard case .announce = action else {
            return XCTFail("removal must announce, got \(action)")
        }
        XCTAssertEqual(session.correction.y, calibration.y, accuracy: 1e-6,
                       "the bud still sits the same way in the ear — keep the calibration")

        // Reconnecting recaptures the reference from whatever pose is current.
        _ = session.deviceMatched(at: 3.0)
        let (q, _) = session.received(report(z: 1.2), at: 3.5)
        XCTAssertEqual(q.w, 1, accuracy: 1e-5, "the reference must have been reset")
    }

    /// Byte 13 changing means the sensor reset underneath us, so the reference pose
    /// describes a pose that no longer exists.
    func testResetCounterChangeRecentersAndSaysSo() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0.5, resetCounter: 3), at: 1.0)
        _ = session.received(report(z: 1.0, resetCounter: 3), at: 1.04)

        let (q, action) = session.received(report(z: 2.0, resetCounter: 4), at: 1.08)
        XCTAssertEqual(q.w, 1, accuracy: 1e-5, "a sensor reset recaptures the reference")
        guard case .announce(let message) = action else {
            return XCTFail("expected an announcement, got \(action)")
        }
        XCTAssertTrue(message.contains("reset"), "message was: \(message)")
    }

    func testExplicitRecenterMakesTheCurrentPoseForward() {
        var session = TrackingSession()
        _ = session.deviceMatched(at: 0)
        _ = session.received(report(z: 0.5), at: 1.0)
        let (turned, _) = session.received(report(z: 1.5), at: 1.04)
        XCTAssertGreaterThan(abs(turned.z), 1e-3)

        session.recenter()
        let (q, _) = session.received(report(z: 1.5), at: 1.08)
        XCTAssertEqual(q.w, 1, accuracy: 1e-5)
    }
}
