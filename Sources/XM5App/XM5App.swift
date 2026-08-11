import AppKit
import SwiftUI

/// Stage 3b task 1 is a gate: does a SwiftUI `MenuBarExtra` work at all inside a
/// hand-assembled SwiftPM bundle? Everything else in this plan assumes it does.
@main
struct XM5App: App {
    var body: some Scene {
        MenuBarExtra("XM5 head tracking", systemImage: "waveform.slash") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Gate task. Nothing is wired up yet.")
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .padding(12)
        }
        .menuBarExtraStyle(.window)
    }
}
