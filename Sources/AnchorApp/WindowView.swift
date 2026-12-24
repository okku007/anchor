import AppKit   // NSPasteboard, for the log's Copy button
import SwiftUI
import AnchorSession

/// The window wears the brand, so it is the one surface where the choice means anything.
///
/// Both knobs are set, from the same resolved value: SwiftUI's environment repaints the
/// brand's colours in the same pass, and the window's appearance carries the AppKit
/// chrome - titlebar, scrollbars, the segmented control - along with it.
private extension Theme {
    var colorScheme: ColorScheme {
        switch self {
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Reaches the hosting window, which SwiftUI's environment cannot repaint on its own.
private struct WindowAppearance: NSViewRepresentable {
    var appearance: NSAppearance?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        // Straight away when the window is there, so the change lands in the same pass
        // that draws it. Deferred only for the first layout, where there is no window
        // yet to carry it.
        if let window = view.window {
            window.appearance = appearance
        } else {
            DispatchQueue.main.async { view.window?.appearance = appearance }
        }
    }
}

/// Setup and diagnostics. The one surface that wears the brand, because the diagnostics
/// panel genuinely is an instrument cluster and the metaphor earns its place there.
struct WindowView: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: Brand.Space.s4) {
                devices
                calibration
                diagnostics
                appearance
            }
            .padding(Brand.Space.s5)
        }
        .frame(width: 560, height: 640)
        .background(Brand.windowBackground)
        // Applied unconditionally. A modifier that comes and goes changes the view's
        // identity, which rebuilds the subtree and throws the scroll position away.
        .environment(\.colorScheme, model.theme.colorScheme)
        .background(WindowAppearance(appearance: model.theme.nsAppearance))
        .onAppear { model.surfaceAppeared() }
        .onDisappear { model.surfaceDisappeared() }
    }

    /// A row rather than a fourth panel: one picker does not earn a card beside
    /// Devices, Calibration and Diagnostics.
    private var appearance: some View {
        HStack(spacing: Brand.Space.s3) {
            Text("APPEARANCE")
                .font(Brand.mono(11, .semibold))
                .tracking(1.4)
                .foregroundStyle(Brand.textSubtle)
            Spacer()
            Picker("Appearance", selection: $model.appearance) {
                ForEach(Appearance.allCases, id: \.self) { choice in
                    Text(choice.rawValue.capitalized).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
        }
        .padding(.horizontal, Brand.Space.s2)
    }

    private var devices: some View {
        Panel(title: "Devices") {
            Readout(label: "input", value: model.snapshot.inputName.isEmpty
                    ? "—" : model.snapshot.inputName)
            Readout(label: "output", value: model.snapshot.outputName.isEmpty
                    ? "—" : model.snapshot.outputName)
            // Both stages, because only seeing one of them is what made the ceiling
            // invisible in the first place.
            Readout(label: "volume",
                    value: model.snapshot.outputVolume.map(volumePercent) ?? "—")
            Readout(label: "system volume",
                    value: model.snapshot.systemVolume.map(volumePercent) ?? "—")
            // A fault is a sentence and wraps; every other state is a reading. Shown
            // one way or the other and never both, so the panel cannot contradict
            // itself about what is going on.
            if case .fault(let message) = model.startupProblem {
                Text(message)
                    .font(Brand.mono(12))
                    .foregroundStyle(Brand.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Readout(label: "status",
                        value: surfaceStatus(switchOn: model.spatialAudioOn,
                                             engaged: model.engaged,
                                             problem: model.startupProblem,
                                             snapshot: model.snapshot))
            }
        }
    }

    private var calibration: some View {
        Panel(title: "Calibration") {
            Readout(label: "in force", value: model.snapshot.calibrationLabel)
            if let remaining = model.snapshot.calibratingSecondsRemaining {
                Readout(label: "sweeping", value: "\(Int(remaining.rounded()))s left")
                Text("Turn your head left and right.")
                    .font(Brand.mono(12))
                    .foregroundStyle(Brand.textMuted)
            } else {
                let availability = calibrateAvailability(for: model.snapshot)
                Button("Calibrate…") { model.beginCalibration() }
                    .disabled(!model.engaged || !availability.enabled)
                if let reason = availability.reason, model.engaged {
                    Text(reason)
                        .font(Brand.mono(11))
                        .foregroundStyle(Brand.textSubtle)
                }
            }
        }
    }

    private var diagnostics: some View {
        Panel(title: "Diagnostics") {
            Readout(label: "yaw", value: String(format: "%+.1f°", model.snapshot.yawDegrees))
            Readout(label: "pitch", value: String(format: "%+.1f°", model.snapshot.pitchDegrees))
            Readout(label: "roll", value: String(format: "%+.1f°", model.snapshot.rollDegrees))
            Readout(label: "rate", value: String(format: "%.1f Hz", model.snapshot.reportsPerSecond))
            Readout(label: "underruns", value: "\(model.snapshot.underruns)")
            Readout(label: "output restarts", value: "\(model.snapshot.outputRestarts)")
            // Two numbers, always: a total on its own has never distinguished device
            // teardown from the render core misbehaving.
            Readout(label: "RT violations",
                    value: "\(model.snapshot.rtTotal) total / \(model.snapshot.rtWhileRendering) rendering")

            Divider().overlay(Brand.hairline)

            HStack {
                Text("LOG").font(Brand.mono(11, .semibold))
                    .tracking(1.4).foregroundStyle(Brand.textSubtle)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        model.log.map(\.text).joined(separator: "\n"), forType: .string)
                }
                .font(Brand.mono(11))
            }

            // Verbatim, selectable, newest last. This is what makes a stranger's bug
            // report usable.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, message in
                        Text(message.text)
                            .font(Brand.mono(11))
                            .foregroundStyle(Brand.textMuted)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: 140)
            .padding(Brand.Space.s2)
            .background(Brand.sunken, in: RoundedRectangle(cornerRadius: Brand.Radius.sm))
        }
    }
}
