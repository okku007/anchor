import XCTest
import CoreAudio
@testable import AnchorLatency

/// Regression coverage for the Stage 2 hot-plug failure: a Bluetooth toggle
/// destroys the XM5's `AudioObjectID`, the reconnect mints a new one, and the
/// engine went on writing into the dead ID forever. Audio only came back by
/// restarting the command, which BUILD_SPEC §5.5's soak forbids.
///
/// The decision is expressed as a pure function over a device list so it can be
/// tested without the HAL, the same way `checkHFP` and `selectSampleRate` are.
/// The UID is the identity that survives the reconnect; the ID never is.
final class OutputDeviceReacquireTests: XCTestCase {

    private func device(id: AudioObjectID, uid: String,
                        name: String = "WF-1000XM5") -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id, uid: uid, name: name,
            inputChannels: 0, outputChannels: 2,
            nominalSampleRate: 44100, availableSampleRates: [44100],
            latencyFrames: 0, safetyOffsetFrames: 0,
            streamLatencyFrames: 0, bufferFrameSize: 256
        )
    }

    func testDeviceStillUnderTheSameIDIsPresent() {
        let devices = [device(id: 71, uid: "xm5-uid")]
        XCTAssertEqual(outputDeviceChange(currentID: 71, uid: "xm5-uid", in: devices),
                       .present)
    }

    func testReconnectedDeviceIsFoundUnderItsNewID() {
        // The reconnect case: same buds, same UID, ID the HAL never reuses.
        let devices = [device(id: 93, uid: "xm5-uid")]
        XCTAssertEqual(outputDeviceChange(currentID: 71, uid: "xm5-uid", in: devices),
                       .movedTo(93))
    }

    func testAbsentDeviceIsGone() {
        let devices = [device(id: 12, uid: "blackhole-uid", name: "BlackHole 2ch")]
        XCTAssertEqual(outputDeviceChange(currentID: 71, uid: "xm5-uid", in: devices),
                       .gone)
    }

    func testMatchIsOnUIDNotOnTheRecycledID() {
        // The dangerous case. The HAL handed our old ID to some other device
        // while the buds came back as 93. Matching on the ID would report
        // `present` and keep rendering into a stranger's device.
        let devices = [
            device(id: 71, uid: "someone-elses-uid", name: "Studio Display Speakers"),
            device(id: 93, uid: "xm5-uid")
        ]
        XCTAssertEqual(outputDeviceChange(currentID: 71, uid: "xm5-uid", in: devices),
                       .movedTo(93))
    }

    func testEmptyDeviceListIsGoneRatherThanPresent() {
        // `DeviceDiscovery.all()` returns [] when the HAL query itself fails.
        // Reporting `present` there would mean a failed query silently looks
        // like healthy audio.
        XCTAssertEqual(outputDeviceChange(currentID: 71, uid: "xm5-uid", in: []),
                       .gone)
    }
}
