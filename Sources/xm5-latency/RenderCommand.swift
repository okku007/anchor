import CoreAudio
import Darwin
import Foundation
import RTPrimitives
import XM5Latency
import XM5Render
import XM5Tracking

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

/// Collects samples for the §3.3 calibration sweep.
///
/// Eight seconds is BUILD_SPEC §3.3's window. Only the render loop touches the
/// samples, but the deadline and the array live together so the loop has one thing
/// to hold and one thing to clear.
private final class CalibrationRun {
    private var samples: [Quaternion] = []
    let deadline: Date

    init(seconds: Double) {
        deadline = Date().addingTimeInterval(seconds)
    }

    func add(_ q: Quaternion) {
        samples.append(q)
    }

    func collected() -> [Quaternion] {
        samples
    }
}

/// Messages from the tracker's thread, drained by the render loop.
///
/// Announcements arrive on the tracker's own thread. Printing there would interleave
/// with the status line mid-escape-sequence, so they are queued and printed from the
/// one thread that owns the terminal.
private final class MessageQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.withLock { messages.append(message) }
    }

    func drain() -> [String] {
        lock.withLock {
            let drained = messages
            messages.removeAll(keepingCapacity: true)
            return drained
        }
    }
}

/// The latest output-device change seen on the HAL's watch queue, consumed by
/// the render loop.
///
/// Only the newest one is kept: a reconnect emits several device-list events in
/// a row, and the loop's job is to act on where things ended up, not to replay
/// the sequence.
private final class DeviceChangeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: OutputDeviceChange?

    func set(_ change: OutputDeviceChange) { lock.withLock { pending = change } }

    func take() -> OutputDeviceChange? {
        lock.withLock {
            let was = pending
            pending = nil
            return was
        }
    }
}

/// Roll about the forward axis, in degrees.
///
/// On the status line deliberately: BUILD_SPEC §3.3's failure mode is spurious roll
/// during yaw turns, so bad or stale calibration becomes something you can watch
/// climb rather than something you vaguely feel as a tilted image.
///
/// Negated, like the yaw and pitch beside it, so the numbers describe the head's own
/// motion rather than the counter-rotating world. Stage 1 printed head angles and an
/// unannounced sign flip between stages would make two runs impossible to compare.
private func rollDegrees(_ q: Quaternion) -> Float {
    let up = rotateIntoHead(conjugate(q), Vector3(x: 0, y: 0, z: 1))
    return -atan2(up.y, up.z) * 180 / .pi
}

func runRender(_ arguments: [String]) {
    let bufferFrames = UInt32(intOption(arguments, "--buffer", default: 256))
    let probeMilliseconds = intOption(arguments, "--probe-delay-ms", default: 150)
    var leftAzimuth = Float(intOption(arguments, "--az-left", default: -30))
    var rightAzimuth = Float(intOption(arguments, "--az-right", default: 30))
    let sampleRate = 44100.0

    // Table first: a missing resource should fail before any device is touched.
    let tableURL: URL?
    if let index = arguments.firstIndex(of: "--hrir"), index + 1 < arguments.count {
        tableURL = URL(fileURLWithPath: arguments[index + 1])
    } else {
        tableURL = hrirResourceURL()
    }
    guard let tableURL else {
        print("""
        No HRIR table found. The bundled resource is missing from this build.
        Generate it with tools/hrir-convert.py, or point at one with --hrir <path>.
        """)
        exit(9)
    }
    let table: HRIRTable
    do {
        table = try HRIRTable(contentsOf: tableURL)
    } catch {
        print("\(error)")
        exit(9)
    }
    guard table.header.sampleRate == sampleRate else {
        print("""
        HRIR table is for \(table.header.sampleRate) Hz but this run needs \(sampleRate) Hz.
        No resampler exists at runtime by design — regenerate the table instead.
        """)
        exit(10)
    }

    guard let blackHoleIn = DeviceDiscovery.find(nameContains: "BlackHole",
                                                 scope: kAudioObjectPropertyScopeInput),
          let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                            scope: kAudioObjectPropertyScopeOutput) else {
        print("Required devices missing. Run `xm5-latency devices` to check.")
        exit(3)
    }
    let hfpStatus = checkHFP(output)
    if hfpStatus != .ok {
        print(EngineError.hfpDetected(output.name, hfpStatus))
        exit(7)
    }

    let handoff = makeOrientationHandoff()
    let renderState = makeBinauralState(table: table, handoff: handoff,
                                        sourceAzimuthsDeg: [leftAzimuth, rightAzimuth],
                                        maxFrames: Int(bufferFrames))
    if arguments.contains("--bypass") { setBypass(renderState, true) }
    var bypassOn = arguments.contains("--bypass")
    var monoMode = false

    // Calibration is loaded before any device work so a rejected file is reported
    // while the terminal is still in a normal state.
    var correction = Quaternion.identity
    var calibrationLabel = "none"
    let calibrationURL = defaultCalibrationURL()
    if !arguments.contains("--no-calibration") {
        do {
            let saved = try loadCalibration(from: calibrationURL)
            correction = yawCorrection(forAxis: saved.axis)
            calibrationLabel = saved.savedAt
            print("""
            Using saved calibration from \(saved.savedAt). \
            If the buds sit differently today, press c to recalibrate.
            """)
        } catch CalibrationStoreError.unreadable {
            // No saved calibration yet is the normal first run, not an error.
        } catch {
            print("\(error)")
        }
    }

    let engine: PassthroughEngine
    do {
        engine = try PassthroughEngine(input: blackHoleIn, output: output,
                                       bufferFrames: bufferFrames,
                                       sampleRate: sampleRate,
                                       render: renderState)
    } catch {
        print("\(error)")
        destroyBinauralState(renderState)
        destroyOrientationHandoff(handoff)
        exit(5)
    }

    if !arguments.contains("--no-trap") { engine.installSafetyTrap() }
    do {
        try engine.start()
    } catch {
        print("\(error)")
        destroyBinauralState(renderState)
        destroyOrientationHandoff(handoff)
        exit(5)
    }

    // The sensor is the default source when present. `k` switches. Only one source
    // publishes at a time, because the handoff is single-writer.
    var keyboardSource = arguments.contains("--keyboard")
    let tracker = HIDHeadTracker(handoff: handoff)
    tracker.correction = correction
    tracker.publishesOrientation = !keyboardSource

    let messages = MessageQueue()
    tracker.onAction = { action in
        guard case .announce(let message) = action else { return }
        messages.append(message)
    }
    tracker.start()

    // BUILD_SPEC §5.5 item 4: the buds vanishing from CoreAudio is a separate
    // failure from the sensor vanishing, and a real disconnect causes both.
    let deviceChange = DeviceChangeBox()
    engine.onOutputDeviceChanged = { change in deviceChange.set(change) }
    engine.watchForDeviceLoss()

    atexit { restoreTerminal() }
    signal(SIGINT) { _ in restoreTerminal(); _exit(130) }
    signal(SIGTERM) { _ in restoreTerminal(); _exit(130) }
    enterRawMode()

    print("""
    Rendering \(blackHoleIn.name) -> \(output.name) through \(table.header.subject).
    Set the system output to BlackHole 2ch and play something.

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

    let keyboard = KeyboardTracker(handoff: handoff, probeDelayMilliseconds: probeMilliseconds)
    var calibrationRun: CalibrationRun?
    // Matching is asynchronous; the announcer's couple of seconds of grace is long
    // enough that a present tracker has always arrived, and short enough to be an
    // answer rather than a silence the user has to interpret.
    var absence = SensorAbsenceAnnouncer()
    let startedAt = Date()
    var running = true
    // The user's own A/B choice, remembered across a disconnect so recovery
    // restores what they were listening to rather than silently landing them in
    // passthrough.
    var bypassBeforeLoss = bypassOn
    var nextReacquire = Date.distantPast
    var lastReacquireError: String?
    // Non-nil while a `b` link cycle is in flight. The verdict is read on this thread
    // once the deadline passes, so no tracker or engine state is read off-thread.
    var reconnectDeadline: Date?
    var sensorBeforeReconnect = false

    func applySources() {
        if monoMode {
            setSourceAzimuth(renderState, 0, 0, 0)
            setSourceAzimuth(renderState, 1, 0, 0)
        } else {
            setSourceAzimuth(renderState, 0, leftAzimuth, 0)
            setSourceAzimuth(renderState, 1, rightAzimuth, 0)
        }
    }
    applySources()

    while running {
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
                tracker.recenter()
            case UInt8(ascii: "m"): monoMode.toggle(); applySources()
            case UInt8(ascii: "["):
                leftAzimuth = min(leftAzimuth + 5, 0)
                rightAzimuth = max(rightAzimuth - 5, 0)
                applySources()
            case UInt8(ascii: "]"):
                leftAzimuth = max(leftAzimuth - 5, -180)
                rightAzimuth = min(rightAzimuth + 5, 180)
                applySources()
            case UInt8(ascii: "s"):
                bypassOn.toggle()
                setBypass(renderState, bypassOn)
                // Pressed while the output device is away, this is the choice the
                // user wants when audio comes back — otherwise recovery would
                // restore the setting from before the disconnect and look like the
                // keypress was ignored.
                if !engine.isRunning { bypassBeforeLoss = bypassOn }
            case UInt8(ascii: "d"): keyboard.toggleProbe()
            case UInt8(ascii: "k"):
                keyboardSource.toggle()
                // Hand the handoff over before the loop's next publish, so the two
                // sources never write in the same instant.
                tracker.publishesOrientation = !keyboardSource
                if !keyboardSource { tracker.recenter() }
                if calibrationRun != nil {
                    // Switching away mid-sweep would leave the correction stuck at
                    // identity with nothing collecting samples.
                    calibrationRun = nil
                    tracker.correction = correction
                    print("\ncalibration abandoned — source switched")
                }
            case UInt8(ascii: "c"):
                if keyboardSource {
                    print("\ncalibration needs the sensor — press k first")
                } else {
                    // Collect RAW relative quaternions: §3.3 solves for the axis
                    // in sensor coordinates, so any correction already in force must
                    // come off first or the solver sees data it has already fixed.
                    tracker.correction = .identity
                    calibrationRun = CalibrationRun(seconds: 8)
                    print("\ncalibrating: turn your head left and right for 8 seconds")
                }
            case UInt8(ascii: "b"):
                // BUILD_SPEC §5.5 as amended: the buds sometimes reconnect without
                // advertising the head-tracker node, and nothing on this side can
                // make them. Cycling the link is the one lever we have.
                //
                // On its own thread, because the cycle blocks for several seconds and
                // this loop is what performs audio recovery and draws the status
                // line. Blocking here would freeze both for exactly the window in
                // which the audio device disappears and comes back.
                if reconnectDeadline != nil {
                    print("\r\u{1B}[Kreconnect already in progress")
                } else if let address = bluetoothAddress(fromDeviceUID: output.uid) {
                    sensorBeforeReconnect = tracker.isConnected
                    reconnectDeadline = Date().addingTimeInterval(15)
                    print("\r\u{1B}[Kreconnecting the buds — audio will stop for a few seconds")
                    Thread.detachNewThread { cycleBluetoothLink(address: address) }
                } else {
                    print("\r\u{1B}[K\(output.name) has no Bluetooth address — cannot reconnect")
                }
            case UInt8(ascii: "q"): running = false
            default: break
            }
        }

        if keyboardSource {
            keyboard.publish()
        } else if let run = calibrationRun {
            // During a calibration sweep the sensor still drives the renderer; the
            // samples are collected from the same stream.
            //
            // The `c` key set tracker.correction to identity before this began, so
            // these samples are RAW relative quaternions. Solving §3.3's axis from
            // already-corrected data would find a near-vertical axis, produce a
            // near-identity correction, and silently throw away the real tilt.
            run.add(readOrientation(handoff))
            if Date() >= run.deadline {
                calibrationRun = nil
                do {
                    let axis = try solveYawAxis(run.collected())
                    correction = yawCorrection(forAxis: axis)
                    tracker.correction = correction
                    let formatter = DateFormatter()
                    formatter.dateFormat = "d MMM"
                    let label = formatter.string(from: Date())
                    try saveCalibration(axis, savedAt: label, to: calibrationURL)
                    calibrationLabel = label
                    print("\ncalibration complete — saved")
                } catch {
                    // Restore whatever correction was in force before the attempt;
                    // a failed calibration must not leave the renderer uncorrected.
                    tracker.correction = correction
                    print("\n\(error)")
                }
            }
        }

        // Handled here rather than in the watcher's callback so `bypassOn`, the
        // status line and the `s` key cannot disagree about what the renderer is
        // doing — and because taking IO down and putting it back up belongs on one
        // thread, which is this one.
        if let change = deviceChange.take() {
            if change == .gone, engine.isRunning {
                // Stop rather than merely bypass. Bypass only changes what the
                // output proc computes, and by this point that proc is bound to a
                // device ID that no longer exists; leaving the input proc running
                // would also fill a ring nothing is draining.
                bypassBeforeLoss = bypassOn
                engine.stop()
                bypassOn = true
                setBypass(renderState, true)
                print("\r\u{1B}[Koutput device disappeared — audio paused; reconnect the buds")
            }
            // Any change means the retry below should not sit out its interval.
            nextReacquire = .distantPast
        }

        // The recovery itself. A reconnect gives the buds a NEW AudioObjectID, so
        // the only way back is to re-resolve by UID and build fresh IOProcs.
        //
        // Retried on a timer instead of purely on the listener's callback because
        // the buds routinely come back on HFP, or mid sample-rate change, and turn
        // usable a second or two later with no further device-list event to notice
        // it by.
        if !engine.isRunning, Date() >= nextReacquire {
            nextReacquire = Date().addingTimeInterval(1)
            do {
                if try engine.reacquireOutput() {
                    bypassOn = bypassBeforeLoss
                    setBypass(renderState, bypassOn)
                    lastReacquireError = nil
                    print("\r\u{1B}[Koutput device back — audio resumed")
                }
            } catch {
                // The same failure repeats every second while the buds sit in HFP.
                // Say it once, and again only if it changes.
                let text = "\(error)"
                if text != lastReacquireError {
                    lastReacquireError = text
                    print("\r\u{1B}[K\(text)")
                }
            }
        }

        // Printing allocates and takes locks, so it happens here on the control
        // thread and never in an IOProc. The counters are atomics the audio
        // thread writes and this loop reads.
        for message in messages.drain() {
            print("\r\u{1B}[K\(message)")
        }

        // Design spec §5.4's two "where did the sensor go" messages. They belong
        // here rather than in the tracker because only this loop can compare the HID
        // state against whether the audio device is still present — which is exactly
        // what separates another device taking the sensor over multipoint from the
        // buds being switched off. Multipoint suppresses the HID node while audio
        // keeps working, and it is the first thing to suspect when tracking never
        // starts.
        //
        // `engine.isRunning`, not a HAL lookup: this runs 25 times a second, and
        // `DeviceDiscovery.deviceExists` enumerates and describes every device in
        // the system on each call. The engine already tracks exactly this, kept
        // current by the device listener and by `reacquireOutput()` above.
        let trackerState = tracker.state

        // The `b` verdict. Deliberately reported from the observed state afterwards
        // rather than from whether the IOBluetooth calls returned success: the link
        // coming back and the head tracker coming back are different questions, and
        // only the second one is why anyone pressed the key.
        if let deadline = reconnectDeadline, Date() >= deadline {
            reconnectDeadline = nil
            let outcome = reconnectOutcome(sensorBefore: sensorBeforeReconnect,
                                           sensorAfter: tracker.isConnected,
                                           audioAfter: engine.isRunning)
            print("\r\u{1B}[K\(outcome.message)")
        }

        if let message = absence.update(state: trackerState,
                                        audioAlive: engine.isRunning,
                                        at: Date().timeIntervalSince(startedAt)) {
            print("\r\u{1B}[K\(message)")
        }

        let stats = engine.stats
        // `output lost` rather than `passthrough` while IO is down: passthrough is
        // a thing you can hear, and this state is silence. Same width as the other
        // two so the fields after it do not jump.
        let mode = !engine.isRunning ? "output lost" : (bypassOn ? "passthrough" : "binaural   ")
        let sourceLabel: String
        if keyboardSource {
            sourceLabel = "keyboard      "
        } else if calibrationRun != nil {
            sourceLabel = "calibrating   "
        } else {
            switch tracker.state {
            case .tracking:  sourceLabel = String(format: "tracking %4.1f Hz", tracker.reportsPerSecond)
            case .stalled:   sourceLabel = "sensor idle   "
            case .removed:   sourceLabel = "disconnected  "
            case .searching: sourceLabel = "no sensor     "
            }
        }
        // The probe silently adds latency, so it announces itself; mono and source
        // spread are audible the moment they change and do not need a readout.
        let probe = keyboard.probeEnabled ? "  probe +\(keyboard.probeDelayMilliseconds)ms" : ""
        // Negated: `rotateIntoHead` reports where the world went, and the world
        // counter-rotates. Stage 1 printed head angles, so these stay head angles.
        let orientation = readOrientation(handoff)
        let (azimuth, elevation) = angles(rotateIntoHead(orientation, Vector3(x: 1, y: 0, z: 0)))
        let yaw = -(azimuth > 180 ? azimuth - 360 : azimuth)
        print(String(format: "\ryaw %+6.1f  pitch %+5.1f  roll %+5.1f  %@  %@  cal %@  under %llu  RT %u%@  ",
                     yaw, -elevation, rollDegrees(orientation),
                     sourceLabel, mode, calibrationLabel,
                     stats.underruns, rt_trap_violation_count(), probe),
              terminator: "")
        fflush(stdout)

        // 25 Hz — the rate BUILD_SPEC §5 Stage 2 specifies for the sensor, so the
        // handoff runs at its real cadence here rather than a convenient one.
        usleep(40_000)
    }

    // Read BEFORE stopping: `stop()` opens a teardown window and resets the
    // rendering-window baseline, so asking afterwards would always report zero.
    let whileRendering = engine.violationsWhileRendering
    let restarts = engine.outputRestarts

    engine.stop()
    tracker.stop()
    restoreTerminal()

    print("frames overflowed: \(binauralFrameOverflows(renderState))")
    print("filter changes:    \(binauralFilterChanges(renderState))")
    print(rtReport(total: rt_trap_violation_count(),
                   whileRendering: whileRendering,
                   restarts: restarts,
                   overflowed: rt_trap_overflowed()))

    destroyBinauralState(renderState)
    destroyOrientationHandoff(handoff)
}
