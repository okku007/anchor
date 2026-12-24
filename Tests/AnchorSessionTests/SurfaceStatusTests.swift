import XCTest
@testable import AnchorSession
import AnchorTracking

/// The buds being off is the most common state this app is ever in, and on 11 Aug the
/// popover answered it with `Required devices missing. Run \`anchor devices\` to
/// check.` — a terminal instruction, in a menu-bar app, for a situation that is not a
/// fault. What the front-end shows is a decision, so it is made here and not in a view.
final class SurfaceStatusTests: XCTestCase {

    private func running(_ build: (inout SessionSnapshot) -> Void = { _ in }) -> SessionSnapshot {
        var s = SessionSnapshot()
        s.engineRunning = true
        build(&s)
        return s
    }

    // MARK: Classifying a startup failure

    func testMissingDevicesIsWaitingRatherThanAFault() {
        XCTAssertEqual(StartupProblem(.devicesMissing), .waitingForDevices)
    }

    func testEveryOtherStartupFailureIsAFaultInTheSessionsOwnWords() {
        let error = SessionStartupError.hrirTableMissing
        XCTAssertEqual(StartupProblem(error), .fault(error.message))
    }

    // MARK: The sentence

    func testSwitchOffSaysOff() {
        XCTAssertEqual(surfaceStatus(switchOn: false, engaged: false,
                                     problem: nil, snapshot: SessionSnapshot()),
                       "Off")
    }

    func testAnEngagedSessionSpeaksForItself() {
        let s = running { $0.tracking = .tracking; $0.reportsPerSecond = 24.9 }
        XCTAssertEqual(surfaceStatus(switchOn: true, engaged: true, problem: nil, snapshot: s),
                       statusText(for: s))
    }

    func testWaitingWithNoProblemYetSaysWaiting() {
        XCTAssertEqual(surfaceStatus(switchOn: true, engaged: false,
                                     problem: nil, snapshot: SessionSnapshot()),
                       "Waiting for the buds")
    }

    /// The regression: with the buds off the app retries every two seconds and every
    /// attempt fails with `.devicesMissing`, so this is what the user reads all day.
    func testMissingDevicesReadsAsWaitingNotAsAnError() {
        XCTAssertEqual(surfaceStatus(switchOn: true, engaged: false,
                                     problem: .waitingForDevices, snapshot: SessionSnapshot()),
                       "Waiting for the buds")
    }

    func testAFaultIsReportedInFull() {
        let hfp = SessionStartupError.handsFreeProfile("WF-1000XM5", .microphoneExposed)
        XCTAssertEqual(surfaceStatus(switchOn: true, engaged: false,
                                     problem: StartupProblem(hfp), snapshot: SessionSnapshot()),
                       hfp.message)
    }

    /// The lock refusal arrives with the switch forced off, and it is the only answer to
    /// "why does this switch do nothing". Silence there is the bug.
    func testAFaultOutranksTheSwitchBeingOff() {
        let refusal = "the CLI is already using the audio devices (pid 42). Quit it first."
        XCTAssertEqual(surfaceStatus(switchOn: false, engaged: false,
                                     problem: .fault(refusal), snapshot: SessionSnapshot()),
                       refusal)
    }

    /// Waiting is not a fault, so it has nothing to say once the user has switched off.
    func testWaitingDoesNotLeakPastTheSwitch() {
        XCTAssertEqual(surfaceStatus(switchOn: false, engaged: false,
                                     problem: .waitingForDevices, snapshot: SessionSnapshot()),
                       "Off")
    }
}
