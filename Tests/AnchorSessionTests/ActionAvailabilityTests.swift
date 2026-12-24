import XCTest
@testable import AnchorSession
import AnchorTracking

/// A disabled control with no reason is a dead end. Every refusal carries why.
final class ActionAvailabilityTests: XCTestCase {

    private func snapshot(_ build: (inout SessionSnapshot) -> Void) -> SessionSnapshot {
        var s = SessionSnapshot()
        s.engineRunning = true
        build(&s)
        return s
    }

    func testReconnectIsOfferedWhenTheSensorIsGoneButAudioIsFine() {
        // Exactly the case the control exists for.
        let s = snapshot { $0.tracking = .removed }
        XCTAssertEqual(reconnectAvailability(for: s), Availability(enabled: true, reason: nil))
    }

    func testReconnectIsRefusedWhileTrackingWorks() {
        let s = snapshot { $0.tracking = .tracking }
        let result = reconnectAvailability(for: s)
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "Head tracking is already working")
    }

    func testReconnectIsRefusedWithNoAudio() {
        // Cycling the link cannot help if the buds are not connected at all.
        let s = snapshot { $0.engineRunning = false; $0.tracking = .removed }
        let result = reconnectAvailability(for: s)
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "Spatial audio is not running")
    }

    func testCalibrateNeedsTheSensor() {
        let s = snapshot { $0.tracking = .removed }
        let result = calibrateAvailability(for: s)
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "Calibration needs the head tracker")
    }

    func testCalibrateIsRefusedOnKeyboardSource() {
        let s = snapshot { $0.tracking = .tracking; $0.source = .keyboard }
        let result = calibrateAvailability(for: s)
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "Switch to the sensor first")
    }

    func testCalibrateIsAllowedWhileTracking() {
        let s = snapshot { $0.tracking = .tracking }
        XCTAssertEqual(calibrateAvailability(for: s), Availability(enabled: true, reason: nil))
    }

    func testEveryRefusalCarriesAReason() {
        let refusals = [
            reconnectAvailability(for: snapshot { $0.tracking = .tracking }),
            calibrateAvailability(for: snapshot { $0.tracking = .removed }),
        ]
        for refusal in refusals {
            XCTAssertNotNil(refusal.reason, "a disabled control with no reason is a dead end")
        }
    }
}

/// The slider drives the buds' own hardware volume, so it needs a running engine and
/// a device that exposes a control at all.
final class VolumeAvailabilityTests: XCTestCase {

    private func snapshot(_ build: (inout SessionSnapshot) -> Void) -> SessionSnapshot {
        var s = SessionSnapshot()
        s.engineRunning = true
        s.outputVolume = 0.5
        build(&s)
        return s
    }

    func testTheSliderIsLiveWhenTheBudsExposeAControl() {
        XCTAssertEqual(volumeAvailability(for: snapshot { _ in }),
                       Availability(enabled: true, reason: nil))
    }

    func testTheSliderIsRefusedWithNoEngine() {
        let result = volumeAvailability(for: snapshot { $0.engineRunning = false })
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "Spatial audio is not running")
    }

    func testTheSliderIsRefusedOnADeviceWithNoVolumeControl() {
        // Multipoint and HFP both land here. A normal state, reported plainly.
        let result = volumeAvailability(for: snapshot { $0.outputVolume = nil })
        XCTAssertFalse(result.enabled)
        XCTAssertEqual(result.reason, "This output has no volume control")
    }

    func testEveryVolumeRefusalCarriesAReason() {
        let refusals = [
            volumeAvailability(for: snapshot { $0.engineRunning = false }),
            volumeAvailability(for: snapshot { $0.outputVolume = nil }),
        ]
        for refusal in refusals {
            XCTAssertNotNil(refusal.reason, "a disabled control with no reason is a dead end")
        }
    }
}
