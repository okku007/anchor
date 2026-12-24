import XCTest
@testable import AnchorSession

/// The switch is a persistent preference, so the app - unlike the CLI - has to decide
/// on its own when to build a session, when to leave one alone, and when to give up on
/// one. `RenderSession.init` probes the HAL, so "try again" is not free.
final class EngagementTests: XCTestCase {

    func testSwitchedOffWithNoSessionDoesNothing() {
        XCTAssertEqual(engagement(desired: false, hasSession: false,
                                  secondsSinceAttempt: 999, secondsPaused: 0), .hold)
    }

    func testSwitchedOffTearsDownALiveSession() {
        // This is the path that restores the user's output device.
        XCTAssertEqual(engagement(desired: false, hasSession: true,
                                  secondsSinceAttempt: 0, secondsPaused: 0), .tearDown)
    }

    func testSwitchedOnWithNoSessionConstructsOnceIntervalHasPassed() {
        XCTAssertEqual(engagement(desired: true, hasSession: false,
                                  secondsSinceAttempt: 2, secondsPaused: 0), .construct)
    }

    func testConstructionIsRateLimited() {
        // init enumerates every device in the system. Retrying every tick would do that
        // 25 times a second - the exact mistake 10 Aug taught us not to make.
        XCTAssertEqual(engagement(desired: true, hasSession: false,
                                  secondsSinceAttempt: 0.5, secondsPaused: 0), .hold)
    }

    func testARenderingSessionIsLeftAlone() {
        XCTAssertEqual(engagement(desired: true, hasSession: true,
                                  secondsSinceAttempt: 0, secondsPaused: 0), .hold)
    }

    func testABriefPauseIsLeftToTheSessionsOwnRecovery() {
        // The Stage 2 path. A 2-8 second bud drop recovers itself; tearing down here
        // would throw away the recovery that was debugged for a whole day.
        XCTAssertEqual(engagement(desired: true, hasSession: true,
                                  secondsSinceAttempt: 0, secondsPaused: 8), .hold)
    }

    func testAPauseThatOutlastsTheGraceIsTornDown() {
        // Which restores the output device - the user has walked away and should get
        // their speakers back rather than a silent BlackHole.
        XCTAssertEqual(engagement(desired: true, hasSession: true,
                                  secondsSinceAttempt: 0, secondsPaused: 61), .tearDown)
    }

    func testTheGraceBoundaryIsInclusive() {
        XCTAssertEqual(engagement(desired: true, hasSession: true,
                                  secondsSinceAttempt: 0, secondsPaused: 60), .tearDown)
    }
}
