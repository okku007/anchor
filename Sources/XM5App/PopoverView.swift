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

            volume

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

    /// The buds' own volume, which is the ceiling BlackHole's slider cannot lift.
    private var volume: some View {
        let availability = volumeAvailability(for: model.snapshot)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Slider(value: $model.outputVolume, in: 0...1)
                    .disabled(!availability.enabled)
                Text(volumePercent(model.outputVolume))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }

            // One or the other, never both: a refusal and an explanation of a
            // working control would contradict each other.
            if !availability.enabled, let reason = availability.reason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if let system = model.snapshot.systemVolume, system < 0.99 {
                // The one state this control cannot otherwise account for: full
                // slider, quiet audio, because the other gain stage is turned down.
                Text("System volume is at \(volumePercent(system)) — the keys move "
                     + "that, this slider moves the buds.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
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
