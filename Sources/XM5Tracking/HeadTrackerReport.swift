import Darwin
import XM5Render

/// Length of an input report from the XM5's head tracker, per BUILD_SPEC §2.5.
public let headTrackerReportLength = 14

/// One decoded input report.
public struct HeadTrackerReport {
    /// Rotation vector in radians: axis × angle, magnitude is the angle.
    public let vx: Float
    public let vy: Float
    public let vz: Float
    /// Byte 13. Stable across a session; a change means the sensor reset and any
    /// captured reference pose describes a pose that no longer exists.
    public let resetCounter: UInt8

    public init(vx: Float, vy: Float, vz: Float, resetCounter: UInt8) {
        self.vx = vx
        self.vy = vy
        self.vz = vz
        self.resetCounter = resetCounter
    }
}

public enum HeadTrackerReportError: Error, CustomStringConvertible {
    case tooShort(Int)
    case wrongReportID(UInt8)

    public var description: String {
        switch self {
        case .tooShort(let length):
            return "head tracker report is \(length) bytes, expected \(headTrackerReportLength)."
        case .wrongReportID(let id):
            return "head tracker report has ID 0x\(String(id, radix: 16)), expected 0x01."
        }
    }
}

/// Decodes an input report.
///
/// **The payload starts at byte offset 1**, after the report ID. BUILD_SPEC §2.5
/// records that parsing from offset 0 produces plausible-but-wrong noise rather than
/// an obvious failure, and that it cost real debugging time. Bytes 7–12 are the
/// gyroscope, which reads as identically zero on firmware 6.1.0 and is ignored.
public func decodeHeadTrackerReport(_ bytes: UnsafePointer<UInt8>,
                                    _ length: Int) throws -> HeadTrackerReport {
    guard length >= headTrackerReportLength else {
        throw HeadTrackerReportError.tooShort(length)
    }
    guard bytes[0] == 0x01 else {
        throw HeadTrackerReportError.wrongReportID(bytes[0])
    }

    func component(_ offset: Int) -> Float {
        let raw = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        return Float(Int16(bitPattern: raw)) / 32767 * .pi
    }

    return HeadTrackerReport(vx: component(1),
                             vy: component(3),
                             vz: component(5),
                             resetCounter: bytes[13])
}

/// BUILD_SPEC §3.1. Reuses `XM5Render`'s implementation, small-angle branch and all,
/// rather than restating the formula and letting the two drift apart.
@inline(__always)
public func quaternion(from report: HeadTrackerReport) -> Quaternion {
    quaternionFromAxisAngle(report.vx, report.vy, report.vz)
}
