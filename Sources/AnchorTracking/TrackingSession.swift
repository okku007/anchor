import Darwin
import AnchorRender

/// BUILD_SPEC §2.6: re-arm when reports are older than this.
public let trackingStallSeconds = 1.5

/// `Sendable` because `SessionSnapshot` carries one across a concurrency boundary.
/// Four cases and no payload, so the conformance costs nothing; public types do not
/// get it inferred, which is the only reason it is spelled out.
public enum TrackingState: Equatable, Sendable {
    case searching
    case tracking
    case stalled
    case removed
}

/// What the caller should do about a state change. Returning actions rather than
/// performing them is what keeps this type free of IOKit and free of the terminal,
/// and therefore testable against a fake clock.
public enum TrackingAction: Equatable {
    case none
    case rearm
    case announce(String)
}

/// The connection state machine, pure over reports and time.
///
/// **`stalled` is normal, not an error.** BUILD_SPEC §2.6 records that the stream
/// stops after ~10 s when the buds are not worn. Taking them out stops reports;
/// putting them back resumes them. Announcing a failure for that would train the
/// user to ignore the messages that matter.
public struct TrackingSession {
    public private(set) var state: TrackingState = .searching
    /// The yaw-axis correction from calibration. Survives disconnects: the bud still
    /// sits the same way in the ear (BUILD_SPEC §5.5 item 3).
    public var correction: Quaternion = .identity

    private var reference: Quaternion?
    private var lastReportTime: Double = 0
    private var lastResetCounter: UInt8?
    private var announcedStall = false

    public init() {}

    public mutating func deviceMatched(at time: Double) -> TrackingAction {
        state = .tracking
        // The reference pose is stale — which way the user faced before is not which
        // way they face now — but the calibration is not.
        reference = nil
        lastResetCounter = nil
        lastReportTime = time
        announcedStall = false
        return .announce("head tracker connected")
    }

    public mutating func deviceRemoved(at time: Double) -> TrackingAction {
        state = .removed
        reference = nil
        lastResetCounter = nil
        lastReportTime = time
        announcedStall = false
        return .announce("buds disconnected — passthrough")
    }

    /// Clears the reference so the next report defines "forward".
    public mutating func recenter() {
        reference = nil
    }

    /// Consumes one report, returning the corrected orientation to publish.
    public mutating func received(_ report: HeadTrackerReport,
                                  at time: Double) -> (Quaternion, TrackingAction) {
        lastReportTime = time

        var action = TrackingAction.none
        if state != .tracking {
            action = announcedStall ? .announce("tracking resumed") : .none
            state = .tracking
            announcedStall = false
        }

        // A changed reset counter means the sensor restarted, so the reference pose
        // describes a pose that no longer exists (BUILD_SPEC §2.5).
        if let previous = lastResetCounter, previous != report.resetCounter {
            reference = nil
            action = .announce("sensor reset — recentered")
        }
        lastResetCounter = report.resetCounter

        let raw = quaternion(from: report)
        if reference == nil {
            reference = raw
        }
        // BUILD_SPEC §3.2 then §3.3, in that order: relative to forward, then
        // corrected for how the bud sits.
        let relative = multiply(conjugate(reference ?? .identity), raw)
        return (applyCorrection(correction, relative), action)
    }

    /// Called on the keepalive timer. Detects the stall and asks for a re-arm.
    public mutating func tick(at time: Double) -> TrackingAction {
        guard state == .tracking || state == .stalled else { return .none }
        guard time - lastReportTime > trackingStallSeconds else { return .none }

        state = .stalled
        if announcedStall { return .rearm }
        announcedStall = true
        return .announce("sensor idle (buds may not be worn)")
    }
}
