import XCTest
@testable import AnchorLatency

/// The renderer requires system output set to BlackHole. If BlackHole is the output
/// and no engine is running, the user hears nothing and nothing explains why - the
/// same failure class as the dead AudioObjectID bug, one level up. The marker is
/// written BEFORE switching, so a force-quit leaves evidence to repair from.
final class OutputRoutingTests: XCTestCase {

    func testNoMarkerMeansNothingToRepair() {
        XCTAssertEqual(routingRepair(marker: nil, engineRunning: false,
                                     currentOutputIsBlackHole: false), .nothingToDo)
    }

    func testMarkerWithSilentOutputIsRestored() {
        // The force-quit case: we switched to BlackHole, died, and nobody restored it.
        let marker = RoutingMarker(previousDeviceUID: "80-99-E7-FC-1F-76:output")
        XCTAssertEqual(routingRepair(marker: marker, engineRunning: false,
                                     currentOutputIsBlackHole: true),
                       .restore(uid: "80-99-E7-FC-1F-76:output"))
    }

    func testMarkerIsClearedWhenTheUserAlreadyMovedOn() {
        // Marker exists but output is no longer BlackHole: the user fixed it by hand.
        // Forcing our remembered device on them would override a deliberate choice.
        let marker = RoutingMarker(previousDeviceUID: "BuiltInSpeakerDevice")
        XCTAssertEqual(routingRepair(marker: marker, engineRunning: false,
                                     currentOutputIsBlackHole: false), .clearStaleMarker)
    }

    func testARunningEngineIsNeverRepairedUnderneath() {
        // A live engine legitimately owns BlackHole as the output. Restoring here
        // would cut audio on a healthy session.
        let marker = RoutingMarker(previousDeviceUID: "BuiltInSpeakerDevice")
        XCTAssertEqual(routingRepair(marker: marker, engineRunning: true,
                                     currentOutputIsBlackHole: true), .nothingToDo)
    }
}

/// Choosing what to hand the output back to when the remembered device is gone.
///
/// The marker records the device the system was on before the takeover, and on this
/// machine that device is usually the earbuds themselves. Restoring them fails the
/// moment they are the thing that disconnected, and the old behaviour then left the
/// system sitting on BlackHole - which is a null sink, so the user hears nothing and
/// has to fix it by hand. macOS itself falls back to the built-in output when
/// Bluetooth headphones vanish; this matches that.
final class RestoreTargetTests: XCTestCase {

    private let blackHole = "BlackHole2ch_UID"
    private let buds = "80-99-E7-FC-1F-76:output"
    private let builtIn = "BuiltInSpeakerDevice"

    func testTheRememberedDeviceWinsWhenItIsHere() {
        XCTAssertEqual(restoreTarget(markedUID: buds,
                                     availableOutputUIDs: [buds, blackHole, builtIn],
                                     blackHoleUID: blackHole),
                       buds)
    }

    func testAnAbsentDeviceFallsBackToTheBuiltInOutput() {
        // The bug this exists for: buds marked, buds gone, user stranded on BlackHole.
        XCTAssertEqual(restoreTarget(markedUID: buds,
                                     availableOutputUIDs: [blackHole, builtIn],
                                     blackHoleUID: blackHole),
                       builtIn)
    }

    func testWithNoBuiltInAnyRealOutputBeatsSilence() {
        // A Mac mini with a dock and no speakers of its own.
        XCTAssertEqual(restoreTarget(markedUID: buds,
                                     availableOutputUIDs: [blackHole, "DockHDMI"],
                                     blackHoleUID: blackHole),
                       "DockHDMI")
    }

    func testBlackHoleIsNeverChosenOnTheUsersBehalf() {
        // Picking it would be choosing silence for them, which is the whole failure.
        XCTAssertNil(restoreTarget(markedUID: buds,
                                   availableOutputUIDs: [blackHole],
                                   blackHoleUID: blackHole))
    }

    func testOtherBlackHoleVariantsAreAlsoRefused() {
        // Same reasoning as systemOutputIsBlackHole: a 16ch variant is just as silent.
        XCTAssertNil(restoreTarget(markedUID: buds,
                                   availableOutputUIDs: ["BlackHole16ch_UID"],
                                   blackHoleUID: blackHole))
    }

    func testDeliberatelyChosenBlackHoleIsStillRestored() {
        // If they were ON BlackHole before the takeover, that is their setup - OBS, a
        // capture chain - and overriding it would be second-guessing a real choice.
        // Only the fallback path refuses BlackHole, never the remembered device.
        XCTAssertEqual(restoreTarget(markedUID: blackHole,
                                     availableOutputUIDs: [blackHole, builtIn],
                                     blackHoleUID: blackHole),
                       blackHole)
    }

    func testNothingToChooseFromIsNil() {
        XCTAssertNil(restoreTarget(markedUID: buds, availableOutputUIDs: [],
                                   blackHoleUID: blackHole))
    }
}
