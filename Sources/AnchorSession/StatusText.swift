import AnchorTracking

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

/// Why the app has no session, as the app reads it rather than as the session threw it.
///
/// The distinction the CLI never had to draw: a terminal is run on purpose and every
/// failure is worth a line, while a menu-bar app spends most of its life with the buds
/// simply not there. That is a state, not a fault, and must not read as one.
public enum StartupProblem: Equatable, Sendable {
    /// The buds or BlackHole are not present. Normal. Retried automatically.
    case waitingForDevices
    /// Something the user has to act on, in the words the session used.
    case fault(String)

    public init(_ error: SessionStartupError) {
        switch error {
        case .devicesMissing:
            self = .waitingForDevices
        default:
            self = .fault(error.message)
        }
    }
}

/// The one sentence a front-end shows, from everything it knows.
///
/// A fault outranks the switch because the lock refusal arrives with the switch forced
/// off, and it is the only answer to "why does this switch do nothing".
public func surfaceStatus(switchOn: Bool,
                          engaged: Bool,
                          problem: StartupProblem?,
                          snapshot: SessionSnapshot) -> String {
    if case .fault(let message) = problem { return message }
    if !switchOn { return "Off" }
    if !engaged { return "Waiting for the buds" }
    return statusText(for: snapshot)
}

/// Volume as the user reads it, clamped and rounded. Shared by the popover and the
/// window so the two surfaces cannot disagree about the same number.
public func volumePercent(_ value: Double) -> String {
    let bounded = value.isFinite ? min(1, max(0, value)) : 0
    return "\(Int((bounded * 100).rounded()))%"
}
