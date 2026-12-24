import XCTest
@testable import AnchorTracking

/// The XM5 sometimes reconnects without advertising its head-tracker HID node, and
/// only a Bluetooth cycle restores it (BUILD_SPEC §5.5, amended 10 Aug 2026). The app
/// cannot change that, so it offers to cycle the link and then reports what actually
/// happened. Both halves of that — finding the device to cycle, and deciding what to
/// tell the user afterwards — are pure, and tested here without touching IOBluetooth.
final class BluetoothLinkTests: XCTestCase {

    // MARK: - Finding the address

    func testAddressComesFromTheAudioDeviceUID() {
        // macOS builds the XM5's CoreAudio UID out of its Bluetooth MAC, so the
        // address never has to be hardcoded or asked for.
        XCTAssertEqual(bluetoothAddress(fromDeviceUID: "80-99-E7-FC-1F-76:output"),
                       "80-99-E7-FC-1F-76")
    }

    func testAddressIsFoundForTheInputNodeToo() {
        XCTAssertEqual(bluetoothAddress(fromDeviceUID: "80-99-E7-FC-1F-76:input"),
                       "80-99-E7-FC-1F-76")
    }

    func testColonSeparatedAddressIsNormalisedToHyphens() {
        // `system_profiler` prints colons; IOBluetoothDevice wants hyphens.
        XCTAssertEqual(bluetoothAddress(fromDeviceUID: "80:99:E7:FC:1F:76"),
                       "80-99-E7-FC-1F-76")
    }

    func testAVirtualDeviceHasNoBluetoothAddress() {
        // BlackHole is not a Bluetooth device, and offering to reconnect it would be
        // nonsense rather than merely useless.
        XCTAssertNil(bluetoothAddress(fromDeviceUID: "BlackHole2ch_UID"))
        XCTAssertNil(bluetoothAddress(fromDeviceUID: "BuiltInSpeakerDevice"))
    }

    func testAMalformedAddressIsRejectedRatherThanPassedThrough() {
        // Six groups of two hex digits, or nothing. Handing IOBluetooth a string that
        // merely looks addressish would fail somewhere less obvious.
        XCTAssertNil(bluetoothAddress(fromDeviceUID: "80-99-E7-FC-1F:output"))
        XCTAssertNil(bluetoothAddress(fromDeviceUID: "ZZ-99-E7-FC-1F-76:output"))
        XCTAssertNil(bluetoothAddress(fromDeviceUID: ""))
    }

    // MARK: - Reporting what happened

    func testSensorReturningIsTheSuccessCase() {
        XCTAssertEqual(reconnectOutcome(sensorBefore: false, sensorAfter: true, audioAfter: true),
                       .sensorReturned)
    }

    func testSensorStillMissingIsReportedRatherThanCalledSuccess() {
        // The case that decides whether this control is honest. Cycling the link is
        // not guaranteed to re-advertise the node, and claiming otherwise would train
        // the user to press a button that does nothing.
        XCTAssertEqual(reconnectOutcome(sensorBefore: false, sensorAfter: false, audioAfter: true),
                       .sensorStillMissing)
    }

    func testDeviceNotComingBackIsDistinctFromTheSensorNotComingBack() {
        // No audio either means the link itself did not re-establish, which says
        // nothing about HID and needs a different message.
        XCTAssertEqual(reconnectOutcome(sensorBefore: false, sensorAfter: false, audioAfter: false),
                       .deviceDidNotReconnect)
    }

    func testCyclingWithAWorkingSensorReportsItWasAlreadyThere() {
        // Pressing it needlessly should not read as a repair.
        XCTAssertEqual(reconnectOutcome(sensorBefore: true, sensorAfter: true, audioAfter: true),
                       .sensorWasAlreadyPresent)
    }

    func testLosingAWorkingSensorToTheCycleIsNotReportedAsSuccess() {
        // Cycling the link while tracking worked and ending up without a sensor is a
        // regression caused by the button itself, and must not be silent.
        XCTAssertEqual(reconnectOutcome(sensorBefore: true, sensorAfter: false, audioAfter: true),
                       .sensorStillMissing)
    }

    func testEveryOutcomeHasSomethingToSay() {
        // A message the user can act on, for each case, or the control is decoration.
        for outcome: ReconnectOutcome in [.sensorReturned, .sensorStillMissing,
                                          .deviceDidNotReconnect, .sensorWasAlreadyPresent] {
            XCTAssertFalse(outcome.message.isEmpty, "\(outcome) has no message")
        }
    }

    func testTheFailureMessageNamesTheRemainingRemedy() {
        // If our own cycle did not do it, the user needs to know the next thing to
        // try rather than being told only that it failed.
        XCTAssertTrue(ReconnectOutcome.sensorStillMissing.message.lowercased()
                        .contains("bluetooth"),
                      "the still-missing message must point at the Bluetooth toggle")
    }
}
