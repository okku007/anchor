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
    if let actual = result.actualBufferFrames {
        if actual != result.bufferFrames {
            warnings.append("requested \(result.bufferFrames) frames but the HAL is actually " +
                            "running \(actual) — this row does not measure what its label claims")
        }
    } else {
        warnings.append("actual buffer size could not be read back — the \(result.bufferFrames) " +
                        "above is only the request, not a confirmed measurement")
    }
    if result.safetyTrapOverflowed {
        warnings.append("RT thread table overflowed — the RT-violation count below may be an " +
                        "undercount and must not be read as a clean pass")
    }
    return warnings
}

func runMeasure(_ arguments: [String]) {
    let trials = intOption(arguments, "--trials", default: 10)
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

    do {
        let sweep = try LatencySweep(blackHole: blackHole, output: output,
                                     microphone: microphone)
        let results = sweep.run(bufferSizes: bufferSizes, trialsPerSize: trials)
        print("")
        for result in results {
            let warnings = bufferSizeWarnings(result)
            guard let stats = result.statistics, result.reliable else {
                print("buffer \(result.bufferFrames): UNRELIABLE — only \(result.validTrials)/\(result.attemptedTrials) trials valid")
                for warning in warnings { print("  WARNING: \(warning)") }
                continue
            }
            print(String(format: "buffer %4d: median %.1f ms  min %.1f  max %.1f  sd %.1f  (%d/%d valid)",
                         result.bufferFrames,
                         stats.median * 1000, stats.minimum * 1000,
                         stats.maximum * 1000, stats.standardDeviation * 1000,
                         result.validTrials, result.attemptedTrials))
            print("  RT violations: \(result.safetyViolations)" +
                  (result.safetyTrapOverflowed ? " (possible UNDERCOUNT, see warning below)" : ""))
            for warning in warnings { print("  WARNING: \(warning)") }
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
case let other:
    if let other { print("unknown command: \(other)") }
    print("""
    usage: xm5-latency <command>

      devices     list CoreAudio devices with latency properties
      passthrough [--buffer N] [--seconds N] [--trap]   pass BlackHole -> XM5
      measure [--trials N]                     sweep buffer sizes and measure latency
    """)
    exit(other == nil ? 1 : 2)
}
