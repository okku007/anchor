import XM5Tracking

/// One sentence for every state a front-end can find itself in.
///
/// Ordered by what the user most needs to know: audio first, because nothing else
/// matters when none is flowing; then whichever source is driving; then the sensor.
public func statusText(for snapshot: SessionSnapshot) -> String {
    if !snapshot.engineRunning { return "Off" }

    if let remaining = snapshot.calibratingSecondsRemaining {
        return "Calibrating · \(Int(remaining.rounded()))s left"
    }

    if snapshot.source == .keyboard { return "Keyboard control" }

    switch snapshot.tracking {
    case .tracking:
        return String(format: "Tracking · %.1f Hz", snapshot.reportsPerSecond)
    case .stalled:
        // BUILD_SPEC §2.6: the stream stops when the buds are not worn. Normal.
        return "Buds not being worn"
    case .removed:
        return "Head tracker disconnected"
    case .searching:
        return "Looking for the head tracker"
    }
}
