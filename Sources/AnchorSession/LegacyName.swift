import Foundation

/// Everything the app saved while it was called XM5HeadTracking.
let legacyFileNames = ["session.lock", "output-routing.json", "calibration.json"]

/// Brings settings over from the old name. Call before taking the instance lock.
///
/// Not hidden inside `defaultCalibrationURL()` and its siblings: tests call those, and
/// would move the user's real files.
public func carryOverLegacyFiles(
    in base: URL = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
) {
    let files = FileManager.default
    let old = base.appendingPathComponent("xm5-latency", isDirectory: true)
    let new = base.appendingPathComponent("Anchor", isDirectory: true)
    guard files.fileExists(atPath: old.path) else { return }
    try? files.createDirectory(at: new, withIntermediateDirectories: true)

    // Moved, not copied: flock follows the file, so a lock held by a running old copy
    // still refuses this one. `moveItem` fails rather than overwriting.
    for name in legacyFileNames {
        try? files.moveItem(at: old.appendingPathComponent(name),
                            to: new.appendingPathComponent(name))
    }
    if let left = try? files.contentsOfDirectory(atPath: old.path), left.isEmpty {
        try? files.removeItem(at: old)
    }
}
