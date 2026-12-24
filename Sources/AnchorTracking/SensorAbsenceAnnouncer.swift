/// Decides when to explain a head tracker that is not there.
///
/// BUILD_SPEC §5.4's two "where did the sensor go" messages, expressed as a rule
/// over state rather than as a reaction to a transition. That distinction is the
/// whole point of this type: the first version fired on the edge where the HID
/// node died, and only if CoreAudio still had the buds at that same instant. A
/// case cycle takes the sensor and the audio device away together, so the test
/// was false exactly when it should have fired — and when audio came back a few
/// seconds later there was no new tracker transition left to hang the message
/// on. The run then sat there reading `disconnected` with no explanation, which
/// is the one thing these messages exist to prevent.
///
/// Sensor absent *and* audio alive is a real, distinct condition: the earbuds
/// keep playing while the HID node disappears from this Mac entirely. Both gone
/// at once is an ordinary disconnect instead, and the audio path reports that
/// itself.
///
/// The messages state that condition and stop there, rather than naming a cause.
/// An earlier version asserted "another device may have taken the buds", because
/// multipoint is the one cause we had confirmed. It was then observed on hardware
/// with multipoint off and no second host connected, so that wording would have
/// sent the user to check something already known to be fine. What the run can
/// honestly report is that the node is absent rather than merely idle — which is
/// the distinction the status line alone cannot make, and the one that tells the
/// user whether to look at the buds or at us.
///
/// Pure over state and time, so it is testable against a fake clock in the way
/// `TrackingSession` beside it is.
public struct SensorAbsenceAnnouncer {

    /// How long `searching` is allowed to last before it counts as absent. HID
    /// matching is asynchronous, so a device that is merely still arriving must
    /// not be announced as missing.
    private let graceSeconds: Double
    private var firstUpdateTime: Double?
    private var explained = false

    public init(graceSeconds: Double = 2) {
        self.graceSeconds = graceSeconds
    }

    /// Returns the message to print, or nil. At most one message per absence:
    /// tracking coming back re-arms it, so a second absence is explained again.
    public mutating func update(state: TrackingState,
                                audioAlive: Bool,
                                at time: Double) -> String? {
        let start = firstUpdateTime ?? time
        if firstUpdateTime == nil { firstUpdateTime = time }

        switch state {
        case .tracking, .stalled:
            // `stalled` is buds-out-of-the-ears, which §2.6 calls normal. The
            // device is still there, so there is nothing to explain.
            explained = false
            return nil

        case .removed:
            guard audioAlive, !explained else { return nil }
            explained = true
            return "head tracker gone, audio still fine — HID node absent, not idle"

        case .searching:
            guard audioAlive, !explained, time - start >= graceSeconds else { return nil }
            explained = true
            return "no head tracker — audio is fine, so the sensor node is not being advertised"
        }
    }
}
