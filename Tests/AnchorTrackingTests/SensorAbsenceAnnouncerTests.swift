import XCTest
@testable import AnchorTracking

/// Regression coverage for a silent Stage 2 verification: after a case cycle the
/// buds came back with audio working and the head tracker gone, and the run said
/// nothing at all about why — the status line read `disconnected` and that was
/// the entire explanation on offer.
///
/// The cause was that the sensor-absence diagnosis was evaluated only at the
/// instant the HID node died, and only if audio was alive
/// at that same instant. A case cycle kills both together, so the check was
/// false exactly when it mattered; audio returning later produced no new tracker
/// transition, so the message never came.
///
/// The rule is therefore a state, not an edge: while the sensor is absent and
/// audio is alive, say so — once per absence, whenever that combination first
/// becomes true.
final class SensorAbsenceAnnouncerTests: XCTestCase {

    func testTrackingSensorSaysNothing() {
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertNil(announcer.update(state: .tracking, audioAlive: true, at: 10))
    }

    func testIdleSensorSaysNothingBecauseIdleIsNormal() {
        // Buds out of the ears stop reporting. BUILD_SPEC §2.6 calls that normal,
        // and it is not a missing device.
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertNil(announcer.update(state: .stalled, audioAlive: true, at: 10))
    }

    func testRemovedSensorWithLiveAudioIsExplainedOnce() {
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertEqual(announcer.update(state: .removed, audioAlive: true, at: 10),
                       "head tracker gone, audio still fine — HID node absent, not idle")
        // Every 40 ms tick asks again; the message must not repeat.
        XCTAssertNil(announcer.update(state: .removed, audioAlive: true, at: 10.04))
        XCTAssertNil(announcer.update(state: .removed, audioAlive: true, at: 60))
    }

    func testRemovedSensorStaysQuietWhileAudioIsAlsoGone() {
        // Both gone is an ordinary disconnect, and the audio path already reports
        // itself. Calling the sensor specially missing here would be noise.
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertNil(announcer.update(state: .removed, audioAlive: false, at: 10))
    }

    func testExplanationArrivesWhenAudioComesBackWithoutTheSensor() {
        // The case-cycle regression, exactly. Both die together, audio returns a
        // few seconds later, the sensor does not. That is the moment the absence
        // becomes both diagnosable and worth reporting.
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertNil(announcer.update(state: .removed, audioAlive: false, at: 10))
        XCTAssertNil(announcer.update(state: .removed, audioAlive: false, at: 11))
        XCTAssertEqual(announcer.update(state: .removed, audioAlive: true, at: 12),
                       "head tracker gone, audio still fine — HID node absent, not idle")
    }

    func testSearchingIsGivenAGracePeriodBeforeBeingCalledAbsent() {
        // HID matching is asynchronous. A device that is simply still arriving
        // must not be announced as missing.
        var announcer = SensorAbsenceAnnouncer(graceSeconds: 2)
        XCTAssertNil(announcer.update(state: .searching, audioAlive: true, at: 0))
        XCTAssertNil(announcer.update(state: .searching, audioAlive: true, at: 1.9))
        XCTAssertEqual(announcer.update(state: .searching, audioAlive: true, at: 2.0),
                       "no head tracker — audio is fine, so the sensor node is not being advertised")
    }

    func testGracePeriodRunsFromTheFirstUpdateNotFromZero() {
        // The announcer is created before the run loop starts; the clock it is
        // handed is the handoff's, which does not start at zero.
        var announcer = SensorAbsenceAnnouncer(graceSeconds: 2)
        XCTAssertNil(announcer.update(state: .searching, audioAlive: true, at: 500))
        XCTAssertNil(announcer.update(state: .searching, audioAlive: true, at: 501.5))
        XCTAssertNotNil(announcer.update(state: .searching, audioAlive: true, at: 502))
    }

    func testASecondAbsenceIsExplainedAgain() {
        // One explanation per absence, not one per run. A user who gets tracking
        // back and then loses it again needs telling again.
        var announcer = SensorAbsenceAnnouncer()
        XCTAssertNotNil(announcer.update(state: .removed, audioAlive: true, at: 10))
        XCTAssertNil(announcer.update(state: .tracking, audioAlive: true, at: 20))
        XCTAssertEqual(announcer.update(state: .removed, audioAlive: true, at: 30),
                       "head tracker gone, audio still fine — HID node absent, not idle")
    }
}
