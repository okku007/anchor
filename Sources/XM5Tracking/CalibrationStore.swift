import Darwin
import Foundation
import XM5Render

public let calibrationFormatVersion = 1

/// BUILD_SPEC §3.3 measured the bud's tilt at 6–7°, stable across runs. Anything
/// approaching 30° is a corrupt file, a different device, or a botched save — not a
/// plausible ear.
public let calibrationMaximumTiltDegrees: Float = 30

public struct StoredCalibration: Codable {
    public let version: Int
    public let axisX: Float
    public let axisY: Float
    public let axisZ: Float
    public let savedAt: String
}

public enum CalibrationStoreError: Error, CustomStringConvertible {
    case unreadable(String)
    case unwritable(String)
    case unsupportedVersion(Int)
    case notFinite
    case notUnitLength(Float)
    case tooFarFromVertical(Float)

    public var description: String {
        switch self {
        case .unreadable(let reason):
            return "saved calibration could not be read: \(reason)"
        case .unwritable(let reason):
            return "calibration could not be saved: \(reason)"
        case .unsupportedVersion(let version):
            return "saved calibration is format version \(version); this build reads \(calibrationFormatVersion)."
        case .notFinite:
            return "saved calibration contains a non-finite axis component."
        case .notUnitLength(let length):
            return "saved calibration axis has length \(length), expected 1."
        case .tooFarFromVertical(let degrees):
            return """
            saved calibration looks wrong (axis \(Int(degrees.rounded()))° off vertical, \
            limit \(Int(calibrationMaximumTiltDegrees))°) — recalibrating.
            """
        }
    }
}

/// `~/Library/Application Support/xm5-latency/calibration.json`.
public func defaultCalibrationURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    return base
        .appendingPathComponent("xm5-latency", isDirectory: true)
        .appendingPathComponent("calibration.json")
}

public func saveCalibration(_ axis: Vector3, savedAt: String, to url: URL) throws {
    let stored = StoredCalibration(version: calibrationFormatVersion,
                                   axisX: axis.x, axisY: axis.y, axisZ: axis.z,
                                   savedAt: savedAt)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(to: url, options: .atomic)
    } catch {
        // Deliberately not `.unreadable`: a full disk or a read-only directory at
        // save time would otherwise print a message about reading, sending the user
        // to look at a file that was never written.
        throw CalibrationStoreError.unwritable(error.localizedDescription)
    }
}

/// Loads and **validates**. Every number here becomes a rotation applied to
/// everything the user hears, so a suspect file is rejected with a reason rather
/// than trusted quietly.
public func loadCalibration(from url: URL) throws -> (axis: Vector3, savedAt: String) {
    let stored: StoredCalibration
    do {
        stored = try JSONDecoder().decode(StoredCalibration.self,
                                          from: Data(contentsOf: url))
    } catch {
        throw CalibrationStoreError.unreadable(error.localizedDescription)
    }

    guard stored.version == calibrationFormatVersion else {
        throw CalibrationStoreError.unsupportedVersion(stored.version)
    }
    guard stored.axisX.isFinite, stored.axisY.isFinite, stored.axisZ.isFinite else {
        throw CalibrationStoreError.notFinite
    }

    let length = sqrt(stored.axisX * stored.axisX
                      + stored.axisY * stored.axisY
                      + stored.axisZ * stored.axisZ)
    guard abs(length - 1) < 1e-3 else {
        throw CalibrationStoreError.notUnitLength(length)
    }

    let tilt = acos(min(max(stored.axisZ, -1), 1)) * 180 / .pi
    guard tilt <= calibrationMaximumTiltDegrees else {
        throw CalibrationStoreError.tooFarFromVertical(tilt)
    }

    return (Vector3(x: stored.axisX, y: stored.axisY, z: stored.axisZ), stored.savedAt)
}
