/// What the app should do about its session this tick.
public enum Engagement: Equatable, Sendable {
    case hold
    case construct
    case tearDown
}

/// The app's session lifecycle, as one decision.
///
/// `secondsPaused` is 0 whenever the session is rendering, so a running session and a
/// freshly paused one are the same input and neither can trip the grace by accident.
///
/// The grace exists because a paused session keeps BlackHole as the system output -
/// restoring the user's device mid-drop would blast their music out of the laptop
/// speakers. Silence is the safe failure for the seconds a reconnect takes; a minute of
/// it means they have walked away and should get their device back.
public func engagement(desired: Bool,
                       hasSession: Bool,
                       secondsSinceAttempt: Double,
                       secondsPaused: Double,
                       retryInterval: Double = 2,
                       pausedGrace: Double = 60) -> Engagement {
    guard desired else {
        return hasSession ? .tearDown : .hold
    }
    guard hasSession else {
        // init enumerates every device in the system, so failure has to cost a wait.
        return secondsSinceAttempt >= retryInterval ? .construct : .hold
    }
    return secondsPaused >= pausedGrace ? .tearDown : .hold
}
