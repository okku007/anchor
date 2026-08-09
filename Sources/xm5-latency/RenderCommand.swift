import CoreAudio
import Darwin
import Foundation
import RTPrimitives
import XM5Latency
import XM5Render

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
      q                  quit

    """)

    let tracker = KeyboardTracker(handoff: handoff, probeDelayMilliseconds: probeMilliseconds)
    var running = true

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
                    case 0x41: tracker.pitchDeg = min(tracker.pitchDeg + 2, 80)   // up
                    case 0x42: tracker.pitchDeg = max(tracker.pitchDeg - 2, -80)  // down
                    case 0x43: tracker.yawDeg -= 2                                // right
                    case 0x44: tracker.yawDeg += 2                                // left
                    default: break
                    }
                }
            case UInt8(ascii: "0"): tracker.yawDeg = 0
            case UInt8(ascii: "9"): tracker.yawDeg = -90
            case UInt8(ascii: "8"): tracker.yawDeg = 180
            case UInt8(ascii: "7"): tracker.yawDeg = 90
            case UInt8(ascii: " "): tracker.recenter()
            case UInt8(ascii: "m"): monoMode.toggle(); applySources()
            case UInt8(ascii: "["):
                leftAzimuth = min(leftAzimuth + 5, 0)
                rightAzimuth = max(rightAzimuth - 5, 0)
                applySources()
            case UInt8(ascii: "]"):
                leftAzimuth = max(leftAzimuth - 5, -180)
                rightAzimuth = min(rightAzimuth + 5, 180)
                applySources()
            case UInt8(ascii: "s"): bypassOn.toggle(); setBypass(renderState, bypassOn)
            case UInt8(ascii: "d"): tracker.toggleProbe()
            case UInt8(ascii: "q"): running = false
            default: break
            }
        }

        tracker.publish()

        // Printing allocates and takes locks, so it happens here on the control
        // thread and never in an IOProc. The counters are atomics the audio
        // thread writes and this loop reads.
        let stats = engine.stats
        let mode = bypassOn ? "passthrough" : "binaural   "
        let probe = tracker.probeEnabled ? "probe +\(tracker.probeDelayMilliseconds)ms" : "probe OFF     "
        let sources = monoMode
            ? "mono centre"
            : String(format: "L %+6.1f  R %+6.1f", leftAzimuth, rightAzimuth)
        print(String(format: "\ryaw %+6.1f  pitch %+5.1f  %@  %@  %@  under %llu  RT %u  ",
                     tracker.yawDeg, tracker.pitchDeg, mode, probe, sources,
                     stats.underruns, rt_trap_violation_count()),
              terminator: "")
        fflush(stdout)

        // 25 Hz — the rate BUILD_SPEC §5 Stage 2 specifies for the sensor, so the
        // handoff runs at its real cadence here rather than a convenient one.
        usleep(40_000)
    }

    engine.stop()
    restoreTerminal()

    let violations = rt_trap_violation_count()
    let overflowed = rt_trap_overflowed()
    print("frames overflowed: \(binauralFrameOverflows(renderState))")
    print("filter changes:    \(binauralFilterChanges(renderState))")
    print("RT violations:     \(violations)" + (overflowed ? " (possible UNDERCOUNT)" : ""))
    if violations > 0 {
        print("""

        Allocation was detected on an audio thread. Stage 0 §2.3's reversal
        condition is met: the render core should move to C. Report this rather
        than working around it.
        """)
    }

    destroyBinauralState(renderState)
    destroyOrientationHandoff(handoff)
}
