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
        print("""
        \(device.name)
          uid:        \(device.uid)
          channels:   in \(device.inputChannels), out \(device.outputChannels)
          rate:       \(String(format: "%.0f", device.nominalSampleRate)) Hz
          available:  [\(rates)]
          latency:    \(device.latencyFrames) frames (output scope)
          safety:     \(device.safetyOffsetFrames) frames
          stream:     \(device.streamLatencyFrames) frames
          buffer:     \(device.bufferFrameSize) frames
          hfp check:  \(checkHFP(device))

        """)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "devices":
    printDevices()
case let other:
    if let other { print("unknown command: \(other)") }
    print("""
    usage: xm5-latency <command>

      devices     list CoreAudio devices with latency properties
    """)
    exit(other == nil ? 1 : 2)
}
