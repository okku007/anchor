import AppKit
import SwiftUI

/// Stage 3b task 1 is a gate: does a SwiftUI `MenuBarExtra` work at all inside a
/// hand-assembled SwiftPM bundle? Everything else in this plan assumes it does.
@main
struct XM5App: App {
    init() {
        Brand.registerFonts()
    }

    var body: some Scene {
        MenuBarExtra("XM5 head tracking", systemImage: "waveform.slash") {
            VStack(alignment: .leading, spacing: 8) {
                Text("JetBrains Mono 0123456789")
                    .font(Brand.mono(14, .medium))
                    .foregroundStyle(Brand.accent)
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .padding(12)
        }
        .menuBarExtraStyle(.window)
    }
}
