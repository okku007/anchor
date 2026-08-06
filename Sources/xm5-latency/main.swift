import Darwin
import XM5Latency

// Subcommands are added by later tasks: devices, passthrough, measure, selftest.
let arguments = Array(CommandLine.arguments.dropFirst())

guard let command = arguments.first else {
    print("usage: xm5-latency <command>")
    print("  (no commands implemented yet)")
    exit(1)
}

print("unknown command: \(command)")
exit(1)
