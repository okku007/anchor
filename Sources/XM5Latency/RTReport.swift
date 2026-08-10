/// Interpreting the real-time allocation trap's count.
///
/// The trap counts every allocation on a thread marked real-time. Stage 0 §2.3's
/// reversal condition is narrower than that: it is the *render core* allocating
/// while it renders. The two diverge whenever an output device dies, because
/// CoreAudio tears down that device's IOProc thread — a thread we marked — and its
/// cleanup allocates.
///
/// Measured on hardware 10 Aug 2026, release build: three `b` reconnects produced
/// three steps in the counter, 0 → 10 → 17 → 24, every one of them inside the window
/// where the output device was gone, with five minutes of flat counting through
/// healthy rendering in between. Before the output-device reacquire existed a restart
/// was a once-a-session event, so this never showed; now it is routine.
///
/// Reporting that as "the render core should move to C" would send someone rewriting
/// working Swift in C on the strength of CoreAudio's own cleanup. So the verdict
/// comes from violations accrued while IO was continuously running, and the total is
/// printed beside it rather than hidden — a diagnostic that hides its raw number is
/// how a real regression gets argued away later.

public enum RTVerdict: Equatable, Sendable {
    case clean
    /// Violations exist, but none while IO was continuously running. Device teardown,
    /// not the render core.
    case teardownOnly
    /// Stage 0 §2.3's reversal condition. No threshold: one allocation on the audio
    /// thread during rendering is the condition.
    case allocatingWhileRendering
}

public func rtVerdict(total: UInt32, whileRendering: UInt32) -> RTVerdict {
    if whileRendering > 0 { return .allocatingWhileRendering }
    return total > 0 ? .teardownOnly : .clean
}

/// The block printed at the end of a `render` run.
///
/// `overflowed` is `rt_trap_overflowed()`: the thread table ran out of slots, so
/// allocations on untracked threads went uncounted. A zero from an overflowed run is
/// not evidence of anything, which is why it is called out on every verdict rather
/// than only on the bad ones.
public func rtReport(total: UInt32,
                     whileRendering: UInt32,
                     restarts: Int,
                     overflowed: Bool) -> String {
    let caveat = overflowed
        ? "\nThe real-time thread table overflowed, so this is a possible UNDERCOUNT — "
          + "allocations on untracked threads were never seen."
        : ""

    switch rtVerdict(total: total, whileRendering: whileRendering) {
    case .clean:
        return "RT violations:     0" + caveat

    case .teardownOnly:
        let plural = restarts == 1 ? "restart" : "restarts"
        return """
        RT violations:     \(total) total, 0 while rendering \
        (across \(restarts) output device \(plural))

        All of them fall in the windows where the output device was gone, which is \
        CoreAudio tearing down its IOProc thread rather than the render core \
        allocating. Stage 0 §2.3 is about allocation while rendering, and by that \
        measure this run is clean.
        """ + caveat

    case .allocatingWhileRendering:
        return """
        RT violations:     \(total) total, \(whileRendering) WHILE RENDERING

        Allocation was detected on an audio thread while IO was running. Stage 0 \
        §2.3's reversal condition is met: the render core should move to C. Report \
        this rather than working around it.
        """ + caveat
    }
}
