import XCTest
@testable import XM5Latency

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
