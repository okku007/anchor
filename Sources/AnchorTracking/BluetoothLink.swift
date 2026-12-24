import Foundation
import IOBluetooth

/// Cycling the Bluetooth link to the buds, and saying honestly what it achieved.
///
/// BUILD_SPEC §5.5, as amended 10 Aug 2026: the XM5 sometimes reconnects with audio
/// working and no head-tracker HID node advertised at all, and a Bluetooth cycle is
/// the only thing observed to bring it back. That is hardware behaviour we cannot
/// change, so the software adapts to it rather than pretending it does not happen.
///
/// The decisions live here as pure functions, and only `cycleBluetoothLink` touches
/// IOBluetooth, so the parts that can be wrong in interesting ways are testable.

/// The Bluetooth MAC embedded in a CoreAudio device UID, or nil if there is none.
///
/// macOS builds a Bluetooth audio device's UID out of its MAC — `80-99-E7-FC-1F-76`
/// with an `:input` or `:output` suffix — so the address never has to be hardcoded
/// or asked for. A virtual device like BlackHole has no such address, and must give
/// nil rather than something that merely looks addressish: handing IOBluetooth a
/// malformed string fails somewhere much less obvious than here.
public func bluetoothAddress(fromDeviceUID uid: String) -> String? {
    let candidate = uid
        .split(separator: ":", omittingEmptySubsequences: false)
        .first
        .map(String.init) ?? uid
    // A UID like "80:99:E7:FC:1F:76" splits on its own separators, so fall back to
    // normalising the whole string when the first component is too short to be an
    // address on its own.
    let normalised = candidate.count >= 17
        ? candidate
        : uid.replacingOccurrences(of: ":", with: "-")

    let groups = normalised.split(separator: "-", omittingEmptySubsequences: false)
    guard groups.count == 6 else { return nil }
    for group in groups {
        guard group.count == 2,
              group.allSatisfy({ $0.isHexDigit }) else { return nil }
    }
    return groups.joined(separator: "-").uppercased()
}

/// What a link cycle actually achieved, in the only terms the user cares about.
public enum ReconnectOutcome: Equatable, Sendable {
    /// The sensor was missing and is now present. The case this control exists for.
    case sensorReturned
    /// The link came back but the buds still are not advertising the HID node. Our
    /// cycle was not enough; the system-level Bluetooth toggle is the next thing.
    case sensorStillMissing
    /// Nothing came back, audio included. Says nothing about HID.
    case deviceDidNotReconnect
    /// Tracking was already working. Pressing this should not read as a repair.
    case sensorWasAlreadyPresent

    public var message: String {
        switch self {
        case .sensorReturned:
            return "reconnected - head tracker is back"
        case .sensorStillMissing:
            return """
                reconnected, but the buds still are not advertising the head tracker. \
                Toggle Bluetooth off and on in System Settings - that is the only \
                thing measured to bring the node back.
                """
        case .deviceDidNotReconnect:
            return "the buds did not reconnect - take them out of the case and retry"
        case .sensorWasAlreadyPresent:
            return "head tracker was already connected - nothing to fix"
        }
    }
}

/// Reads the state either side of a link cycle.
///
/// `sensorBefore` true with `sensorAfter` false is deliberately reported as
/// `sensorStillMissing` rather than as anything gentler: cycling the link while
/// tracking worked and ending up without a sensor is a regression this control
/// caused, and it must not be silent.
public func reconnectOutcome(sensorBefore: Bool,
                             sensorAfter: Bool,
                             audioAfter: Bool) -> ReconnectOutcome {
    if sensorAfter { return sensorBefore ? .sensorWasAlreadyPresent : .sensorReturned }
    return audioAfter ? .sensorStillMissing : .deviceDidNotReconnect
}

/// Closes and reopens the baseband link to a paired device. Blocking; never call it
/// from the render loop or an IOProc - `render` runs it on its own thread so audio
/// recovery and the status line keep working through the gap.
///
/// Returns false when the device is not paired or the reopen failed outright. A true
/// return means only that the link came back, NOT that the head tracker did - that
/// question is `reconnectOutcome`'s, answered after the fact by looking at the
/// tracker rather than by trusting this call.
@discardableResult
public func cycleBluetoothLink(address: String, pauseSeconds: Double = 3) -> Bool {
    guard let device = IOBluetoothDevice(addressString: address) else { return false }
    device.closeConnection()
    // The link takes a moment to drop, and reopening into a half-torn-down
    // connection is how the prototype's "needs a Bluetooth toggle" state was reached
    // in the first place (§5.5).
    Thread.sleep(forTimeInterval: pauseSeconds)
    return device.openConnection() == kIOReturnSuccess
}
