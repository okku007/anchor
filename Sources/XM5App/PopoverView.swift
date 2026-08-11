import AppKit
import SwiftUI
import XM5Session

/// The everyday surface. Deliberately native: it opens beside Wi-Fi and volume, and
/// anything hand-painted here reads as a foreign object. System materials also mean
/// light/dark, the user's accent colour and accessibility come for free.
struct PopoverView: View {
    @Bindable var model: AppModel
    var openWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Spatial audio", isOn: $model.spatialAudioOn)
                .toggleStyle(.switch)
                .font(.headline)

            Text(statusLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            LabeledAction(title: "Recenter", shortcut: "⌥⌘R",
                          enabled: model.engaged, reason: model.hotkeyProblem) {
                model.recenter()
            }

            LabeledAction(title: "Bypass A/B",
                          trailing: model.snapshot.bypassed ? "passthrough" : "binaural",
                          enabled: model.engaged, reason: nil) {
                model.toggleBypass()
            }

            let reconnect = reconnectAvailability(for: model.snapshot)
            LabeledAction(title: "Reconnect buds",
                          enabled: model.engaged && reconnect.enabled,
                          reason: reconnect.reason) {
                model.requestReconnect()
            }

            Divider()

            HStack {
                let calibrate = calibrateAvailability(for: model.snapshot)
                Button("Calibrate…") {
                    model.beginCalibration()
                    openWindow()
                }
                .disabled(!model.engaged || !calibrate.enabled)
                .help(calibrate.reason ?? "")

                Spacer()
                Button("Open window", action: openWindow)
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .font(.callout)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { model.surfaceAppeared() }
        .onDisappear { model.surfaceDisappeared() }
    }

    private var statusLine: String {
        surfaceStatus(switchOn: model.spatialAudioOn,
                      engaged: model.engaged,
                      problem: model.startupProblem,
                      snapshot: model.snapshot)
    }
}

/// A row that always says why it cannot act.
///
/// A disabled control with no explanation is a dead end, which is the whole reason
/// `Availability` carries a reason at all.
private struct LabeledAction: View {
    var title: String
    var shortcut: String? = nil
    var trailing: String? = nil
    var enabled: Bool
    var reason: String?
    var action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: action) {
                HStack {
                    Text(title)
                    Spacer()
                    if let trailing {
                        Text(trailing).foregroundStyle(.secondary)
                    }
                    if let shortcut {
                        Text(shortcut).foregroundStyle(.tertiary)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!enabled)

            if !enabled, let reason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
