import Darwin
import XM5Latency

// Pay the one-time timebase init lock here, off any future real-time thread,
// before anything else runs.
HostTime.warmUp()

// Subcommands are added by later tasks: devices, passthrough, measure, selftest.
let arguments = Array(CommandLine.arguments.dropFirst())

guard let command = arguments.first else {
    print("usage: xm5-latency <command>")
    print("  (no commands implemented yet)")
    exit(1)
}

print("unknown command: \(command)")
exit(1)
