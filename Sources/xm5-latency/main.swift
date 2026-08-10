import CoreAudio
import Foundation
import XM5Latency

// Forces HostTime's lazily-initialized mach timebase to be read here, on a
// normal thread, rather than inside an IOProc where the one-time-init lock
// would violate the real-time rule. Added by the Task 2 review fix; keep it
// first.
HostTime.warmUp()

func printDevices() {
    let devices = DeviceDiscovery.all()
    guard !devices.isEmpty else {
        print("No CoreAudio devices found.")
        return
    }
    for device in devices {
        let rates = device.availableSampleRates
            .map { String(format: "%.0f", $0) }
            .joined(separator: ", ")
        // A property the HAL refused to answer is defaulted to 0 in the
        // model, which would otherwise be indistinguishable from a genuine
        // zero reading — mark it explicitly instead of printing the default.
        func frames(_ value: UInt32, _ name: String) -> String {
            device.unreadableProperties.contains(name) ? "(unreadable)" : "\(value) frames"
        }
        print("""
        \(device.name)
          uid:        \(device.uid)
          channels:   in \(device.inputChannels), out \(device.outputChannels)
          rate:       \(String(format: "%.0f", device.nominalSampleRate)) Hz
          available:  [\(rates)]
          latency:    \(frames(device.latencyFrames, "latency")) (output scope)
          safety:     \(frames(device.safetyOffsetFrames, "safety"))
          stream:     \(frames(device.streamLatencyFrames, "stream"))
          buffer:     \(frames(device.bufferFrameSize, "buffer"))
          hfp check:  \(checkHFP(device))

        """)
    }
}

func intOption(_ arguments: [String], _ name: String, default fallback: Int) -> Int {
    guard let index = arguments.firstIndex(of: name),
          index + 1 < arguments.count,
          let value = Int(arguments[index + 1]) else { return fallback }
    return value
}

func runPassthrough(_ arguments: [String]) {
    let bufferOption = intOption(arguments, "--buffer", default: 256)
    guard let bufferFrames = UInt32(exactly: bufferOption), bufferFrames > 0 else {
        print("invalid --buffer value: \(bufferOption) (must be a positive integer)")
        exit(6)
    }
    let seconds = intOption(arguments, "--seconds", default: 30)

    guard let input = DeviceDiscovery.find(nameContains: "BlackHole",
                                           scope: kAudioObjectPropertyScopeInput) else {
        print(EngineError.deviceNotFound("BlackHole 2ch"))
        print("Install it from https://existential.audio/blackhole/ and set it as the system output.")
        exit(3)
    }
    guard let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                            scope: kAudioObjectPropertyScopeOutput) else {
        print(EngineError.deviceNotFound("WF-1000XM5"))
        print("Connect the earbuds and try again.")
        exit(4)
    }

    do {
        let engine = try PassthroughEngine(input: input, output: output,
                                           bufferFrames: bufferFrames)
        let trapEnabled = arguments.contains("--trap")
        if trapEnabled { engine.installSafetyTrap() }
        try engine.start()
        print("Passthrough running: \(input.name) -> \(output.name), buffer \(bufferFrames) frames.")
        print("Play something and set the system output to BlackHole 2ch. Running for \(seconds)s.")
        Thread.sleep(forTimeInterval: Double(seconds))
        engine.stop()

        let stats = engine.stats
        print("""

        frames in / out:   \(stats.framesIn) / \(stats.framesOut)
        overruns:          \(stats.overruns)
        underruns:         \(stats.underruns)
        ring fill:         \(stats.ringFillFrames) frames
        IOProc mean / max: \(String(format: "%.1f", stats.meanProcSeconds * 1e6)) / \
        \(String(format: "%.1f", stats.maxProcSeconds * 1e6)) µs
        """)
        if trapEnabled {
            print("RT violations:     \(engine.safetyViolations)")
            if engine.safetyTrapOverflowed {
                print("""
                WARNING: RT thread table overflowed — more real-time threads were \
                marked than the trap can track. The violation count above may be an \
                undercount and must not be read as a clean pass.
                """)
            }
        }
    } catch {
        print(error)
        exit(5)
    }
}

/// Diagnostics that must accompany a `BufferSizeResult` row regardless of
/// whether it made the reliability bar — a reader must never see a bare
/// figure that silently substituted the requested value for what the
/// hardware actually did, or a clean-looking RT-violation count that might
/// be an undercount.
func bufferSizeWarnings(_ result: BufferSizeResult) -> [String] {
    var warnings: [String] = []

    guard result.engine != nil else {
        // No engine ever started for this row; `runOne` already printed the
        // error inline. Read-back warnings here would only add noise about
        // properties that were never going to be read.
        warnings.append("no engine ran for this buffer size — see the error printed above " +
                        "during the run; nothing in this row was measured")
        return warnings
    }

    // Both halves, not just one: `PassthroughEngine.init` sets the buffer size
    // on the input device as well as the output, so checking one leaves the
    // other free to clamp silently (Task 8 review, I1).
    func checkReadBack(_ actual: UInt32?, _ deviceName: String) {
        guard let actual else {
            warnings.append("\(deviceName)'s actual buffer size could not be read back — the " +
                            "\(result.bufferFrames) in this row's label is only the request, " +
                            "not a confirmed measurement")
            return
        }
        if actual != result.bufferFrames {
            warnings.append("requested \(result.bufferFrames) frames but \(deviceName) is " +
                            "actually running \(actual) — this row does not measure what its " +
                            "label claims")
        }
    }
    checkReadBack(result.actualOutputBufferFrames, result.outputDeviceName)
    checkReadBack(result.actualInputBufferFrames, result.inputDeviceName)

    if result.safetyTrapOverflowed == true {
        warnings.append("RT thread table overflowed — this row's RT-violation count may be an " +
                        "undercount and must not be read as a clean pass")
    }
    if !result.inputPathTrusted {
        warnings.append("--allow-unreadable-input-path was in force and this row's microphone " +
                        "had unreadable input-path properties — every figure in this row is " +
                        "inflated by an unknown amount and must not be published")
    }
    return warnings
}

func runMeasure(_ arguments: [String]) {
    let trials = intOption(arguments, "--trials", default: 10)
    guard trials > 0 else {
        print("invalid --trials value: \(trials) (must be a positive integer)")
        exit(6)
    }
    // Escape hatch for LatencySweep's input-path guard. Opt-in only, and every
    // row it lets through is marked untrusted in the summary.
    let allowUnreadableInputPath = arguments.contains("--allow-unreadable-input-path")
    let bufferSizes: [UInt32] = [64, 128, 256, 512]

    guard let blackHole = DeviceDiscovery.find(nameContains: "BlackHole",
                                               scope: kAudioObjectPropertyScopeOutput) else {
        print("BlackHole 2ch not found. Install it from https://existential.audio/blackhole/")
        exit(3)
    }
    guard let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                            scope: kAudioObjectPropertyScopeOutput) else {
        print("WF-1000XM5 not found. Connect the earbuds and try again.")
        exit(4)
    }
    guard let microphone = findBuiltInMicrophone() else {
        print("Built-in microphone not found.")
        exit(6)
    }

    let hfpStatus = checkHFP(output)
    if hfpStatus != .ok {
        print(EngineError.hfpDetected(output.name, hfpStatus))
        exit(7)
    }

    print("""
    Measuring: \(blackHole.name) -> \(output.name), captured on \(microphone.name).
    Hold one earbud about 10 cm from the microphone and keep the room quiet.
    \(trials) trials per buffer size.

    """)

    // A run below the floor can never be marked reliable, so say so up front
    // rather than letting every row read as a rejected measurement at the end
    // (Task 8 review, D1).
    if trials < LatencySweep.minimumValidTrials {
        print("""
        NOTE: --trials \(trials) is below the \(LatencySweep.minimumValidTrials)-trial reliability floor.
        This exercises the whole pipeline, but no buffer size can be published however
        well it goes. Use --trials \(LatencySweep.minimumValidTrials) or more for a figure that counts.

        """)
    }
    if allowUnreadableInputPath {
        print("""
        WARNING: --allow-unreadable-input-path is in force. If any microphone input-path
        property is unreadable it will be treated as 0, inflating every figure below by an
        unknown amount. Rows measured this way are marked and must not be published.

        """)
    }

    do {
        let sweep = try LatencySweep(blackHole: blackHole, output: output,
                                     microphone: microphone,
                                     allowUnreadableInputPath: allowUnreadableInputPath)
        let results = sweep.run(bufferSizes: bufferSizes, trialsPerSize: trials)
        print("")
        for result in results {
            if result.reliable, let stats = result.statistics {
                print(String(format: "buffer %4d: median %.1f ms  min %.1f  max %.1f  sd %.1f  (%d/%d valid, %@)",
                             result.bufferFrames,
                             stats.median * 1000, stats.minimum * 1000,
                             stats.maximum * 1000, stats.standardDeviation * 1000,
                             result.validTrials, result.attemptedTrials,
                             result.verdict.description))
            } else {
                print("buffer \(result.bufferFrames): \(result.verdict)")
                if let stats = result.statistics {
                    // Shown for diagnosis, never as a result — the verdict
                    // above says why these must not be read as a measurement.
                    print(String(format: "  (diagnostic only, NOT a figure: median %.1f ms  min %.1f  max %.1f  sd %.1f)",
                                 stats.median * 1000, stats.minimum * 1000,
                                 stats.maximum * 1000, stats.standardDeviation * 1000))
                }
            }

            // Printed for every row, published or not. The runs whose figures
            // are in doubt are exactly the ones whose real-time safety and
            // ring-buffer counters matter most, and both used to be visible
            // only on the reliable branch (Task 8 review, I2 and I5).
            if let engine = result.engine {
                print("  RT violations: \(engine.safetyViolations)" +
                      (engine.safetyTrapOverflowed ? " (possible UNDERCOUNT, see WARNING)" : ""))
                print("  ring: \(engine.stats.overruns) overruns, " +
                      "\(engine.stats.underruns) underruns, " +
                      "\(engine.stats.ringFillFrames) frames standing fill")
            } else {
                print("  RT violations: not measured — no engine ran for this buffer size")
            }
            for warning in bufferSizeWarnings(result) { print("  WARNING: \(warning)") }
        }
    } catch {
        print(error)
        exit(5)
    }
}

/// Warns when a soak row's actual buffer size diverges from what it
/// requested, or could not be read back at all — mirrors
/// `LatencySweep.reportBufferReadBack` (Task 9 fix round 1, I2): a clamped
/// device would otherwise leave a row's label describing a configuration the
/// hardware never actually ran, with no visible symptom.
func reportSoakBufferReadBack(requested: UInt32, actual: UInt32?, deviceName: String) {
    if let actual, actual != requested {
        print("  WARNING: requested \(requested) frames but \(deviceName) is actually " +
              "running \(actual) — this row does not measure what its \(requested)-frame " +
              "label claims")
    } else if actual == nil {
        print("  WARNING: could not read back the actual buffer size on \(deviceName)")
    }
}

func runSoakCommand(_ arguments: [String]) {
    let secondsOption = intOption(arguments, "--seconds", default: 60)
    guard secondsOption > 0 else {
        print("invalid --seconds value: \(secondsOption) (must be a positive integer)")
        exit(6)
    }
    let seconds = Double(secondsOption)
    let bufferSizes: [UInt32] = [64, 128, 256, 512]

    guard let input = DeviceDiscovery.find(nameContains: "BlackHole",
                                           scope: kAudioObjectPropertyScopeInput) else {
        print("BlackHole 2ch not found.")
        exit(3)
    }
    guard let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                            scope: kAudioObjectPropertyScopeOutput) else {
        print("WF-1000XM5 not found.")
        exit(4)
    }

    print("Soaking each buffer size for \(Int(seconds))s. Play continuous audio into BlackHole.\n")
    for bufferFrames in bufferSizes {
        do {
            let result = try runSoak(input: input, output: output,
                                     bufferFrames: bufferFrames, seconds: seconds)
            // "not measured" rather than a fabricated 0 — reachable when too
            // few samples were taken to fit a line, or the actual buffer size
            // could not be read back (Task 9 fix round 1, I3).
            let driftText = result.driftPPM.map { String(format: "%+.1f ppm", $0) } ?? "not measured"
            let loadText = result.procLoadPercent.map { String(format: "%.1f%%", $0) } ?? "not measured"
            print(String(format: "buffer %4d: over %d  under %d  drift %@  load %@  max %.1f µs  RT violations %d%@",
                         result.bufferFrames, result.overruns, result.underruns,
                         driftText, loadText, result.maxProcSeconds * 1e6, result.safetyViolations,
                         result.safetyTrapOverflowed ? " (possible UNDERCOUNT, see WARNING)" : ""))
            // The trap tracks a fixed-size table of thread IDs; a reported 0
            // after an overflow means "we stopped counting", not "clean". The
            // marker is on the number itself (so the row cannot be copy-
            // pasted without it) AND on this line beneath it, matching
            // `runMeasure`'s convention exactly (Task 9 fix round 1, M1;
            // Task 8 review I2/M2).
            if result.safetyTrapOverflowed {
                print("  WARNING: RT thread table overflowed — the RT violations count above " +
                      "may be an undercount and must not be read as a clean pass")
            }
            reportSoakBufferReadBack(requested: result.bufferFrames,
                                     actual: result.actualOutputBufferFrames,
                                     deviceName: output.name)
            reportSoakBufferReadBack(requested: result.bufferFrames,
                                     actual: result.actualInputBufferFrames,
                                     deviceName: input.name)
        } catch {
            print("buffer \(bufferFrames): \(error)")
        }
    }
}

/// The gate before the gate (Task 10): points the whole measurement harness
/// at the built-in speakers, a path whose delay is known to be small, and
/// checks it recovers a plausible number. If it cannot, `runMeasure`'s
/// Bluetooth figure means nothing.
func runSelfTest(_ arguments: [String], sampleRate: Double = 44100) -> SelfTestResult {
    let trials = intOption(arguments, "--trials", default: 10)
    guard trials > 0 else {
        print("invalid --trials value: \(trials) (must be a positive integer)")
        exit(6)
    }

    guard let blackHole = DeviceDiscovery.find(nameContains: "BlackHole",
                                               scope: kAudioObjectPropertyScopeOutput) else {
        print("BlackHole 2ch not found.")
        exit(3)
    }
    guard let speakers = findBuiltInSpeakers() else {
        print("Built-in speakers not found.")
        exit(8)
    }
    guard let microphone = findBuiltInMicrophone() else {
        print("Built-in microphone not found.")
        exit(6)
    }

    // Both ClickSource and PassthroughEngine open their IOProcs directly on
    // the device id they are given — neither goes anywhere near the system's
    // default output device. "Set the system volume" therefore names the
    // wrong control whenever \(speakers.name) is not itself the current
    // default output: the media keys and the Sound pane's main slider would
    // be adjusting whatever IS default (e.g. BlackHole), not the speakers
    // this test actually measures (Task 10 review, I4).
    print("""
    Self-test: \(blackHole.name) -> \(speakers.name), captured on \(microphone.name).
    This drives \(speakers.name) directly, regardless of the system's default output — raise
    ITS volume, not "the system volume": if it is not the current default, select it once in
    System Settings -> Sound -> Output (or Audio MIDI Setup) to set its level to roughly
    half, then switch the default back afterwards if you need it elsewhere. Keep the room
    quiet.

    """)

    // A run below the floor can never be marked PASS or FAIL on trial
    // agreement, so say so up front rather than letting the run print a FAIL
    // banner it cannot back up (Task 8 review, D1; Task 10 review, I5).
    if trials < LatencySweep.minimumValidTrials {
        print("""
        NOTE: --trials \(trials) is below the \(LatencySweep.minimumValidTrials)-trial reliability floor.
        This exercises the whole pipeline, but the self-test cannot be marked PASS or FAIL on
        trial agreement however well it goes. Use --trials \(LatencySweep.minimumValidTrials) or
        more for a run that counts.

        """)
    }

    do {
        // Threaded, not defaulted, when `runReport` calls this (Directive B;
        // Task 11 review, M8) — the standalone `selftest` command keeps the
        // parameter's own default since it has no sibling sweep or soak to
        // agree with.
        let sweep = try LatencySweep(blackHole: blackHole, output: speakers,
                                     microphone: microphone, sampleRate: sampleRate)
        let results = sweep.run(bufferSizes: [256], trialsPerSize: trials)
        guard let row = results.first else {
            print("selftest: no result produced.")
            exit(5)
        }
        let result = evaluateSelfTest(row.statistics, verdict: row.verdict)

        if let stats = result.statistics {
            print(String(format: "\nself-test: median %.1f ms  sd %.1f ms  (%d valid)",
                         stats.median * 1000, stats.standardDeviation * 1000,
                         stats.sampleCount))
        }

        // Show the correction this run subtracted from every trial, printed
        // unconditionally rather than only when it happens to differ from a
        // stale snapshot — the operator otherwise sees a corrected figure
        // with no way to check what produced it. This is what makes the
        // input-path sign and the possible bufferFrameSize double-count
        // checkable by inspection against a chain model (Task 10 review, I1).
        if let mic = row.inputPathMicrophone {
            let acoustic = LatencySweep.acousticDistanceMetres / LatencySweep.speedOfSound
            print(String(format: "input path subtracted: %.2f ms  (latency %d + safety %d + " +
                         "stream %d + buffer %d frames @ %.0f Hz on %@)",
                         inputPathSeconds(mic) * 1000, mic.latencyFrames, mic.safetyOffsetFrames,
                         mic.streamLatencyFrames, mic.bufferFrameSize, mic.nominalSampleRate,
                         mic.name))
            print(String(format: "acoustic flight time subtracted: %.3f ms  (%.0f mm @ %.0f m/s)",
                         acoustic * 1000, LatencySweep.acousticDistanceMetres * 1000,
                         LatencySweep.speedOfSound))
        } else {
            print("input path: not measured — no engine ran for this buffer size")
        }

        // Printed regardless of PASS/FAIL: the one command whose entire
        // output is "the measurement rig is trustworthy" must not decline to
        // look at whether it logged RT violations or ring overruns while
        // producing that verdict (Task 8 review, I2 and I5; Task 10 review,
        // I3). Also carries the untrusted-input-path warning, since
        // `bufferSizeWarnings` checks `inputPathTrusted` too.
        if let engine = row.engine {
            print("RT violations: \(engine.safetyViolations)" +
                  (engine.safetyTrapOverflowed ? " (possible UNDERCOUNT, see WARNING)" : ""))
            print("ring: \(engine.stats.overruns) overruns, " +
                  "\(engine.stats.underruns) underruns, " +
                  "\(engine.stats.ringFillFrames) frames standing fill")
        } else {
            print("RT violations: not measured — no engine ran for this buffer size")
        }
        for warning in bufferSizeWarnings(row) { print("WARNING: \(warning)") }

        if result.passed {
            print("\nPASS — the measurement rig is trustworthy.")
        } else if case .tooFewTrialsAttempted = result.verdict {
            // Not a FAIL: the run never attempted enough trials to clear the
            // reliability floor, so it could not have earned a verdict
            // either way (Task 8 review, D1; Task 10 review, I5) — the NOTE
            // above already said this before the run started.
            print("\nINCONCLUSIVE — \(result.verdict.description)")
        } else {
            // Two distinct conditions, reported separately: a ceiling miss
            // and disagreeing trials are different problems with different
            // remedies, and a bare FAIL that conflates them sends the
            // operator down the wrong path (human-partner ruling).
            print("\nFAIL — the rig did not recover a trustworthy built-in-speaker latency:")
            if !result.ceilingCleared {
                if let stats = result.statistics {
                    print(String(format: "  median %.1f ms does not clear the %d ms ceiling — " +
                                 "a genuine built-in-speaker path should land in the low tens " +
                                 "of milliseconds.",
                                 stats.median * 1000, Int(result.ceilingSeconds * 1000)))
                } else {
                    print("  no trial produced a usable latency figure at all.")
                }
            }
            if !result.trialsAgree {
                print("  \(result.verdict.description)")
            }
            print("\nDo not trust any Bluetooth figure until this passes.")
        }
        return result
    } catch {
        print(error)
        exit(5)
    }
}

/// Full run: self-test, sweep, soak, and the `docs/latency.md` deliverable
/// (Task 11). Reuses `runSelfTest`'s own exit behaviour — it exits the
/// process itself on a missing device, but returns (rather than exiting) on
/// FAIL, so a failed self-test still reaches `renderReport` and the report is
/// still written; only the verdict is withheld (human-partner ruling).
func runReport(_ arguments: [String]) {
    // ONE binding, threaded into every consumer, so the sweep, the soak and
    // the report can never disagree about what rate ran (Directive B).
    let sampleRate = 44100.0

    let trials = intOption(arguments, "--trials", default: 10)
    guard trials > 0 else {
        print("invalid --trials value: \(trials) (must be a positive integer)")
        exit(6)
    }
    let soakSeconds = Double(intOption(arguments, "--soak-seconds", default: 60))
    guard soakSeconds > 0 else {
        print("invalid --soak-seconds value: \(Int(soakSeconds)) (must be a positive integer)")
        exit(6)
    }
    let allowUnreadableInputPath = arguments.contains("--allow-unreadable-input-path")
    let bufferSizes: [UInt32] = [64, 128, 256, 512]

    // Fail fast on the two devices `runSelfTest` never itself looks for —
    // it validates against BlackHole's OUTPUT scope and the built-in
    // speakers, not BlackHole's INPUT scope or the XM5. Before this check,
    // an operator missing either of those sat through the whole multi-minute
    // self-test only to be told afterwards that a required device was
    // missing (Task 11 review, M9). The devices `runSelfTest` DOES check
    // (BlackHole output, the built-in microphone) are deliberately left to
    // its own guards below: those already fail immediately, with their own
    // specific message and exit code, so this check must not shadow them.
    guard DeviceDiscovery.find(nameContains: "BlackHole",
                               scope: kAudioObjectPropertyScopeInput) != nil,
          DeviceDiscovery.find(nameContains: "WF-1000XM5",
                               scope: kAudioObjectPropertyScopeOutput) != nil else {
        print("Required devices missing. Run `xm5-latency devices` to check.")
        exit(3)
    }

    // The gate before the gate. It exits the process itself on a missing
    // device, so nothing below runs against a rig that never validated.
    let selfTest = runSelfTest(arguments, sampleRate: sampleRate)

    guard let blackHoleOut = DeviceDiscovery.find(nameContains: "BlackHole",
                                                  scope: kAudioObjectPropertyScopeOutput),
          let blackHoleIn = DeviceDiscovery.find(nameContains: "BlackHole",
                                                 scope: kAudioObjectPropertyScopeInput),
          let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                            scope: kAudioObjectPropertyScopeOutput),
          let microphone = findBuiltInMicrophone() else {
        print("Required devices missing. Run `xm5-latency devices` to check.")
        exit(3)
    }

    do {
        print("\nSweeping buffer sizes...\n")
        let sweep = try LatencySweep(blackHole: blackHoleOut, output: output,
                                     microphone: microphone,
                                     sampleRate: sampleRate,
                                     allowUnreadableInputPath: allowUnreadableInputPath)
            .run(bufferSizes: bufferSizes, trialsPerSize: trials)

        print("\nSoaking...\n")
        var soaks: [SoakResult] = []
        for bufferFrames in bufferSizes {
            soaks.append(try runSoak(input: blackHoleIn, output: output,
                                     bufferFrames: bufferFrames, seconds: soakSeconds,
                                     sampleRate: sampleRate))
            print("  buffer \(bufferFrames) done")
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let markdown = renderReport(ReportInput(
            generatedAt: formatter.string(from: Date()),
            outputDevice: output, inputDevice: blackHoleIn, microphone: microphone,
            sweep: sweep, soaks: soaks, selfTest: selfTest, sampleRate: sampleRate))

        try writeReport(markdown, to: "docs/latency.md")
        print("\nWrote docs/latency.md")

        // Say it on the terminal too — an operator who never opens the file
        // must not be left thinking a verdict was issued.
        let blockers = verdictBlockers(sweep: sweep, soaks: soaks, selfTest: selfTest)
        if !blockers.isEmpty {
            print("\nNO VERDICT ISSUED — \(blockers.count) blocking condition(s). See the report.")
        }
    } catch {
        print(error)
        exit(5)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "devices":
    printDevices()
case "passthrough":
    runPassthrough(arguments)
case "measure":
    runMeasure(arguments)
case "soak":
    runSoakCommand(arguments)
case "selftest":
    _ = runSelfTest(arguments)
case "report":
    runReport(arguments)
case "render":
    runRender(arguments)
case let other:
    if let other { print("unknown command: \(other)") }
    print("""
    usage: xm5-latency <command>

      devices     list CoreAudio devices with latency properties
      passthrough [--buffer N] [--seconds N] [--trap]   pass BlackHole -> XM5
      measure [--trials N] [--allow-unreadable-input-path]
                  sweep buffer sizes and measure latency
      soak [--seconds N]                       dropouts, clock drift, IOProc load
      selftest [--trials N]                    validate the rig against built-in speakers
      report [--trials N] [--soak-seconds N]   full run; writes docs/latency.md
      render [--buffer N] [--az-left D] [--az-right D] [--probe-delay-ms N]
             [--hrir PATH] [--bypass] [--no-trap] [--keyboard] [--no-calibration]
                                               binaural render with head tracking
    """)
    exit(other == nil ? 1 : 2)
}
