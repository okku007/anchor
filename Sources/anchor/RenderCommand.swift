import Darwin
import Foundation
import RTPrimitives
import AnchorLatency
import AnchorRender
import AnchorSession
import AnchorTracking

/// Terminal raw mode, saved and restored.
///
/// Leaving the terminal in raw mode with echo disabled gives the user an
/// unusable shell. `restore` therefore runs from `atexit` AND from the signal
/// handlers: `atexit` alone misses SIGINT, and a signal handler alone misses
/// `exit()` calls from error paths.
/// `nonisolated(unsafe)` because a signal handler cannot participate in Swift's
/// concurrency model at all — it is a C function pointer that may fire on any
/// thread — and the saved attributes must be reachable from it. Safe here by
/// construction: `enterRawMode` runs once before the render loop starts, and
/// `restoreTerminal` is idempotent under `termiosSaved`, so the only possible
/// concurrent access is two restores racing to write `false` after both have
/// already restored the same saved value.
private nonisolated(unsafe) var savedTermios = termios()
private nonisolated(unsafe) var termiosSaved = false

/// Set by the SIGINT/SIGTERM handler, read by the render loop.
///
/// The handler cannot shut the session down itself. `stop()` takes CoreAudio's locks
/// and allocates, and a signal handler may do neither — a Ctrl-C that lands inside the
/// HAL would deadlock against the lock it is already holding. So the handler does the
/// one thing it is allowed to do, and the loop performs the ordinary shutdown on its
/// next pass, within a tick. That shutdown is what hands the system output back; before
/// routing existed, `_exit` from the handler cost nothing but a missing newline.
///
/// A second signal is taken as "I meant it" and leaves immediately, on the assumption
/// that the loop is wedged. The output device is then left on BlackHole, which is
/// exactly the case the marker on disk exists to repair at the next launch.
/// `nonisolated(unsafe)` for the same reason as the termios state above: a signal
/// handler is a C function pointer outside Swift's concurrency model entirely.
private nonisolated(unsafe) var interrupted = sig_atomic_t(0)

private func enterRawMode() {
    guard tcgetattr(STDIN_FILENO, &savedTermios) == 0 else { return }
    termiosSaved = true
    var raw = savedTermios
    raw.c_lflag &= ~(UInt(ECHO) | UInt(ICANON))
    raw.c_cc.16 = 0   // VMIN  — return immediately
    raw.c_cc.17 = 0   // VTIME — with no timeout
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
}

func restoreTerminal() {
    guard termiosSaved else { return }
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &savedTermios)
    termiosSaved = false
    print("")
}

/// Orientation produced from keypresses, then optionally delayed.
///
/// The probe delays ORIENTATION ONLY, never audio. That is what makes the A/B
/// isolate tracking lag from everything else in the chain.
///
/// Stays in the CLI rather than moving into `RenderSession`: it is a keyboard, and
/// the session's business is the sensor. It writes into the session's handoff, which
/// is safe only because `setSource(.keyboard)` has taken the sensor off it first —
/// the handoff has exactly one writer.
private final class KeyboardTracker {
    private let handoff: OrientationHandoff
    private let probeTicks: Int
    private var ring: [Quaternion]
    private var writeIndex = 0
    private var probeOn = false

    var yawDeg: Float = 0
    var pitchDeg: Float = 0

    init(handoff: OrientationHandoff, probeDelayMilliseconds: Int) {
        self.handoff = handoff
        // The control thread ticks at 25 Hz, so one tick is 40 ms.
        self.probeTicks = max(1, Int((Double(probeDelayMilliseconds) / 40.0).rounded()))
        self.ring = Array(repeating: .identity, count: probeTicks + 1)
    }

    var probeEnabled: Bool { probeOn }
    var probeDelayMilliseconds: Int { probeTicks * 40 }

    func toggleProbe() { probeOn.toggle() }

    func recenter() {
        yawDeg = 0
        pitchDeg = 0
    }

    /// Called once per 25 Hz tick.
    func publish() {
        // Yaw about z (up), then pitch about y (left). Composed in that order so
        // pitch is applied in the already-yawed frame, which is how a head moves.
        let yaw = quaternionFromAxisAngle(0, 0, yawDeg * .pi / 180)
        let pitch = quaternionFromAxisAngle(0, pitchDeg * .pi / 180, 0)
        let current = normalized(multiply(yaw, pitch))

        ring[writeIndex] = current
        writeIndex = (writeIndex + 1) % ring.count
        // Oldest entry is the one about to be overwritten next tick.
        let delayed = ring[writeIndex]

        publishOrientation(handoff, probeOn ? delayed : current)
    }
}

/// Prints one session message where it belongs relative to the status line.
///
/// `.newLine` leaves the status line standing and prints under it; the status line is
/// drawn with a leading `\r` and no terminator, so `.replacingCurrentLine` erases it
/// first rather than printing over the top of it.
private func printMessage(_ message: SessionMessage) {
    switch message.placement {
    case .newLine:
        print("\n\(message.text)")
    case .replacingCurrentLine:
        print("\r\u{1B}[K\(message.text)")
    }
}

/// The terminal front-end over `RenderSession`.
///
/// Everything here is terminal: raw mode, key parsing, the status line, and a sleep
/// that sets the tick rate. The engine, the tracker, calibration and the recovery
/// paths live in the session, so the app can have all of them without a tty.
func runRender(_ arguments: [String]) {
    carryOverLegacyFiles()

    // One front-end owns the devices at a time. Held for the whole run: `lock` is a
    // local here, and this function does not return until the run is over.
    let lock = InstanceLock()
    if let refusal = lockRefusal(lock.acquire(name: "the render command")) {
        print(refusal)
        exit(6)
    }

    let bufferFrames = UInt32(intOption(arguments, "--buffer", default: 256))
    let probeMilliseconds = intOption(arguments, "--probe-delay-ms", default: 150)
    var leftAzimuth = Float(intOption(arguments, "--az-left", default: -30))
    var rightAzimuth = Float(intOption(arguments, "--az-right", default: 30))
    let sampleRate = 44100.0

    // nil means "use the bundled table"; the session resolves it and fails before any
    // device is touched if there is none.
    let tableURL: URL?
    if let index = arguments.firstIndex(of: "--hrir"), index + 1 < arguments.count {
        tableURL = URL(fileURLWithPath: arguments[index + 1])
    } else {
        tableURL = nil
    }

    let session: RenderSession
    do {
        session = try RenderSession(
            bufferFrames: bufferFrames,
            sampleRate: sampleRate,
            tableURL: tableURL,
            sourceAzimuthsDeg: [leftAzimuth, rightAzimuth],
            installsSafetyTrap: !arguments.contains("--no-trap"),
            loadsSavedCalibration: !arguments.contains("--no-calibration"))
    } catch let error as SessionStartupError {
        print(error.message)
        exit(error.exitCode)
    } catch {
        print("\(error)")
        exit(5)
    }

    // Before anything is taken over: a previous run may have died holding the system
    // output, and that is silence the user is sitting in right now.
    session.repairRoutingIfNeeded()

    // The saved-calibration note, the reason a saved file was rejected, and any repair
    // just performed. Printed before the terminal changes mode, which is where these
    // have always appeared.
    for message in session.drainMessages() { print(message.text) }

    if arguments.contains("--bypass") { session.setBypass(true) }
    var keyboardSource = arguments.contains("--keyboard")
    if keyboardSource { session.setSource(.keyboard) }
    var monoMode = false

    do {
        try session.start()
    } catch let error as SessionStartupError {
        print(error.message)
        exit(error.exitCode)
    } catch {
        print("\(error)")
        exit(5)
    }

    atexit { restoreTerminal() }
    signal(SIGINT) { _ in
        if interrupted != 0 { restoreTerminal(); _exit(130) }
        interrupted = 1
    }
    signal(SIGTERM) { _ in
        if interrupted != 0 { restoreTerminal(); _exit(130) }
        interrupted = 1
    }
    enterRawMode()

    print("""
    Rendering \(session.inputName) -> \(session.outputName) through \(session.hrirSubject).
    System output is now BlackHole 2ch; play something. Your own device comes back
    when this quits.

      left/right arrows  yaw          up/down arrows  pitch
      0 9 8 7            snap source to 0 / 90 / 180 / 270 degrees
      space              recenter     m   single centred source
      [ ]                narrow / widen source separation
      s                  bypass A/B (binaural <-> passthrough)
      d                  toggle the +\(probeMilliseconds) ms tracking-lag probe
      k                  switch source (sensor <-> keyboard)
      c                  calibrate the yaw axis (8 s of turning)
      b                  reconnect the buds (when the sensor will not come back)
      q                  quit

    """)

    let keyboard = KeyboardTracker(handoff: session.orientationHandoff,
                                   probeDelayMilliseconds: probeMilliseconds)
    var running = true
    // Seeded so the quit path below has something to read even in the impossible case
    // of a run that never completes a tick.
    var snapshot = SessionSnapshot()

    func applySources() {
        if monoMode {
            session.setSourceAzimuths(left: 0, right: 0)
        } else {
            session.setSourceAzimuths(left: leftAzimuth, right: rightAzimuth)
        }
    }
    applySources()

    while running {
        // Ctrl-C and SIGTERM leave by the same door as `q`, so the output device is
        // restored and the diagnostics still print.
        if interrupted != 0 { running = false }

        // Non-blocking read. Arrow keys arrive as ESC '[' followed by A-D.
        var byte: UInt8 = 0
        while read(STDIN_FILENO, &byte, 1) == 1 {
            switch byte {
            case 0x1B:
                var bracket: UInt8 = 0
                var code: UInt8 = 0
                if read(STDIN_FILENO, &bracket, 1) == 1, bracket == 0x5B,
                   read(STDIN_FILENO, &code, 1) == 1 {
                    switch code {
                    case 0x41: keyboard.pitchDeg = min(keyboard.pitchDeg + 2, 80)   // up
                    case 0x42: keyboard.pitchDeg = max(keyboard.pitchDeg - 2, -80)  // down
                    case 0x43: keyboard.yawDeg -= 2                                 // right
                    case 0x44: keyboard.yawDeg += 2                                 // left
                    default: break
                    }
                }
            case UInt8(ascii: "0"): keyboard.yawDeg = 0
            case UInt8(ascii: "9"): keyboard.yawDeg = -90
            case UInt8(ascii: "8"): keyboard.yawDeg = 180
            case UInt8(ascii: "7"): keyboard.yawDeg = 90
            case UInt8(ascii: " "):
                keyboard.recenter()
                session.recenter()
            case UInt8(ascii: "m"): monoMode.toggle(); applySources()
            case UInt8(ascii: "["):
                leftAzimuth = min(leftAzimuth + 5, 0)
                rightAzimuth = max(rightAzimuth - 5, 0)
                applySources()
            case UInt8(ascii: "]"):
                leftAzimuth = max(leftAzimuth - 5, -180)
                rightAzimuth = min(rightAzimuth + 5, 180)
                applySources()
            // Read the current position from the session rather than from a mirror of
            // our own: a device loss forces bypass on and recovery puts it back, so a
            // local copy would be stale exactly when the user reaches for the key.
            case UInt8(ascii: "s"): session.setBypass(!session.isBypassed)
            case UInt8(ascii: "d"): keyboard.toggleProbe()
            case UInt8(ascii: "k"):
                keyboardSource.toggle()
                session.setSource(keyboardSource ? .keyboard : .sensor)
            case UInt8(ascii: "c"): session.beginCalibration()
            case UInt8(ascii: "b"): session.requestReconnect()
            case UInt8(ascii: "q"): running = false
            default: break
            }
        }

        if keyboardSource { keyboard.publish() }

        snapshot = session.tick()

        // Printing allocates and takes locks, so it happens here on the control
        // thread and never in an IOProc.
        for message in session.drainMessages() { printMessage(message) }

        // `output lost` rather than `passthrough` while IO is down: passthrough is
        // a thing you can hear, and this state is silence. Same width as the other
        // two so the fields after it do not jump.
        let mode = !snapshot.engineRunning
            ? "output lost"
            : (snapshot.bypassed ? "passthrough" : "binaural   ")
        let sourceLabel: String
        if snapshot.source == .keyboard {
            sourceLabel = "keyboard      "
        } else if snapshot.calibratingSecondsRemaining != nil {
            sourceLabel = "calibrating   "
        } else {
            switch snapshot.tracking {
            case .tracking:  sourceLabel = String(format: "tracking %4.1f Hz", snapshot.reportsPerSecond)
            case .stalled:   sourceLabel = "sensor idle   "
            case .removed:   sourceLabel = "disconnected  "
            case .searching: sourceLabel = "no sensor     "
            }
        }
        // The probe silently adds latency, so it announces itself; mono and source
        // spread are audible the moment they change and do not need a readout.
        let probe = keyboard.probeEnabled ? "  probe +\(keyboard.probeDelayMilliseconds)ms" : ""
        print(String(format: "\ryaw %+6.1f  pitch %+5.1f  roll %+5.1f  %@  %@  cal %@  under %llu  RT %u%@  ",
                     snapshot.yawDegrees, snapshot.pitchDegrees, snapshot.rollDegrees,
                     sourceLabel, mode, snapshot.calibrationLabel,
                     snapshot.underruns, snapshot.rtTotal, probe),
              terminator: "")
        fflush(stdout)

        // 25 Hz — the rate BUILD_SPEC §5 Stage 2 specifies for the sensor, so the
        // handoff runs at its real cadence here rather than a convenient one.
        usleep(40_000)
    }

    // Taken from the last snapshot, i.e. from BEFORE stopping: `stop()` opens a
    // teardown window and resets the rendering-window baseline, so asking afterwards
    // would always report zero.
    let whileRendering = snapshot.rtWhileRendering
    let restarts = snapshot.outputRestarts

    session.stop()
    restoreTerminal()

    print("frames overflowed: \(session.frameOverflows)")
    print("filter changes:    \(session.filterChanges)")
    print(rtReport(total: rt_trap_violation_count(),
                   whileRendering: whileRendering,
                   restarts: restarts,
                   overflowed: rt_trap_overflowed()))

    // A signalled run is still a signalled run: it now gets to shut down first, but
    // the exit code it reports is the one it always reported.
    if interrupted != 0 { exit(130) }
}
