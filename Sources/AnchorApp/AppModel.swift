import AppKit
import Foundation
import Observation
import SwiftUI
import AnchorSession

/// Everything the app knows, in one place on the main actor.
///
/// The session is optional on purpose: "no session" is a normal state, not an error.
/// The buds are away more often than they are here, and the app has to sit patiently
/// through that rather than treating it as a failure to report.
///
/// This is the CLI's loop with the terminal removed. It reads keys from SwiftUI instead
/// of a tty and draws into views instead of a status line, but the order of operations
/// inside `tick()` is the same one the Stage 2 runbook signed off.
@MainActor
@Observable
final class AppModel {

    /// One per process, because the instance lock allows exactly one anyway and the
    /// terminate handler has to reach the same object the scenes are drawing.
    ///
    /// Old settings come over first: `init` reads the preferences and takes the lock.
    static let shared: AppModel = {
        carryOverLegacyFiles()
        carryOverLegacyPreferences()
        return AppModel()
    }()

    // MARK: Published state

    private(set) var snapshot = SessionSnapshot()
    private(set) var log: [SessionMessage] = []
    private(set) var engaged = false
    /// Why there is no session: either the buds are simply away, or something the user
    /// has to act on. Cleared the moment a session comes up.
    private(set) var startupProblem: StartupProblem?
    private(set) var hotkeyProblem: String?

    /// Persisted, because a switch you must re-flip after every bud reconnect is one
    /// you stop using. See the 11 Aug design note.
    ///
    /// Written through a computed property so the app can put the switch back without
    /// persisting the refusal or re-entering `tick()`.
    var spatialAudioOn: Bool {
        get { desiredOn }
        set {
            desiredOn = newValue
            UserDefaults.standard.set(newValue, forKey: Self.switchKey)
            // The retry interval throttles the background loop, which would otherwise
            // enumerate every audio device on the machine twice a second. A person
            // flipping the switch is not that loop, and waiting up to two seconds to be
            // told the devices are taken reads as the app ignoring the click.
            if newValue { lastAttempt = .distantPast }
            // Act now rather than up to a second from now: this is the one piece of
            // state the user changes by hand and expects to hear immediately.
            tick()
        }
    }

    /// The window's theme. Persisted for the same reason the switch is: a choice you
    /// must re-make every launch is one you stop making.
    var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.stored, forKey: Self.appearanceKey) }
    }

    /// Not persisted. The buds keep their own volume across connections; storing a
    /// copy would duplicate the very state whose staleness caused this feature.
    var outputVolume: Double {
        get { pendingVolume ?? snapshot.outputVolume ?? 0 }
        set {
            pendingVolume = newValue
            pendingVolumeSetAt = Date()
            session?.setOutputVolume(newValue)
        }
    }

    /// The same value as `outputVolume`, but honest about not having one. The slider
    /// needs a Double and falls back to 0; a reading that says "0%" when the buds are
    /// at full is a different thing from one that says it does not know.
    var outputVolumeReading: String {
        (pendingVolume ?? snapshot.outputVolume).map(volumePercent) ?? "—"
    }

    /// What macOS is doing right now, watched rather than sampled once, so `system`
    /// keeps following it while the window is open.
    private(set) var systemIsDark = NSApplication.shared.effectiveAppearance.isDark

    /// The one answer every surface is painted from. Resolved, never absent: AppKit and
    /// SwiftUI disagree about what an unset appearance means, so neither is asked.
    var theme: Theme { AnchorSession.theme(appearance, systemIsDark: systemIsDark) }

    // MARK: Private

    private static let switchKey = "spatialAudioOn"
    private static let appearanceKey = "appearance"
    private static let logLimit = 200
    /// Long enough for a write to reach the buds and come back on a later tick.
    ///
    /// Must stay longer than `RenderSession.volumeReadInterval` (0.2 s) plus a tick,
    /// or the read-back lands before the echo expires and the slider jumps backwards.
    private static let volumeEchoSettle: TimeInterval = 0.3

    private var desiredOn: Bool
    private var session: RenderSession?
    private var timer: Timer?
    private var visibleSurfaces = 0
    private var lastAttempt = Date.distantPast
    private var pausedSince: Date?
    /// The slider's value while the finger is down. The throttled write and the
    /// tick's read-back disagree mid-drag, and letting the snapshot win makes the
    /// slider jump backwards under the finger.
    private var pendingVolume: Double?
    private var pendingVolumeSetAt: Date?
    private let lock = InstanceLock()
    private let hotkey = GlobalHotkey()
    private var systemAppearance: NSKeyValueObservation?

    init() {
        desiredOn = UserDefaults.standard.bool(forKey: Self.switchKey)
        appearance = Appearance(stored: UserDefaults.standard.string(forKey: Self.appearanceKey))
        if let refusal = lockRefusal(lock.acquire(name: "the menu-bar app")) {
            startupProblem = .fault(refusal)
            desiredOn = false
        }
        rescheduleTimer()

        systemAppearance = NSApplication.shared.observe(\.effectiveAppearance) { app, _ in
            MainActor.assumeIsolated { AppModel.shared.systemIsDark = app.effectiveAppearance.isDark }
        }

        // Recenter is the most-used action and the one most often wanted without
        // looking at the screen.
        hotkeyProblem = hotkey.register { [weak self] in
            MainActor.assumeIsolated { self?.recenter() }
        }
    }

    // MARK: Commands

    func recenter() { session?.recenter() }
    func toggleBypass() { session.map { $0.setBypass(!$0.isBypassed) } }
    func beginCalibration() { session?.beginCalibration() }
    func requestReconnect() { session?.requestReconnect() }

    /// A surface is a popover or a window. While one is on screen the tick has to run at
    /// the sensor's real rate; with none, once a second is plenty to notice the buds
    /// arriving. A menu-bar app that runs a 25 Hz timer all day is rude to the battery.
    func surfaceAppeared() {
        visibleSurfaces += 1
        rescheduleTimer()
    }

    func surfaceDisappeared() {
        visibleSurfaces = max(0, visibleSurfaces - 1)
        rescheduleTimer()
    }

    /// The last thing this process does.
    ///
    /// Nothing else runs it: `NSApplication.terminate` does not unwind the app, so a
    /// session left running here dies holding the system output on BlackHole - silence,
    /// with no app left on screen to explain it. That is the failure c093f67 was about,
    /// reached through a different door. The CLI has always had the equivalent in its
    /// `atexit` and signal handlers.
    func shutDown() {
        timer?.invalidate()
        timer = nil
        tearDown()
        lock.release()
    }

    // MARK: The periodic body

    func tick() {
        switch engagement(desired: spatialAudioOn,
                          hasSession: session != nil,
                          secondsSinceAttempt: Date().timeIntervalSince(lastAttempt),
                          secondsPaused: pausedSince.map { -$0.timeIntervalSinceNow } ?? 0) {
        case .hold:
            break
        case .construct:
            construct()
        case .tearDown:
            tearDown()
        }

        if let session {
            snapshot = session.tick()
            append(session.drainMessages())
            // Tracked here rather than inside the session because the grace is the
            // app's policy: the CLI has no equivalent and should not grow one.
            if snapshot.engineRunning {
                pausedSince = nil
            } else if pausedSince == nil {
                pausedSince = Date()
            }
        }

        // Hand the slider back to the device once the write has had time to land.
        if let setAt = pendingVolumeSetAt,
           Date().timeIntervalSince(setAt) > Self.volumeEchoSettle {
            pendingVolume = nil
            pendingVolumeSetAt = nil
        }

        engaged = session != nil
        rescheduleTimer()
    }

    // MARK: Session lifecycle

    private func construct() {
        lastAttempt = Date()

        // Re-checked rather than trusted from launch: the switch can be turned on at any
        // time, including after the CLI took the devices, and nothing else stops two
        // front-ends rendering at once. Idempotent, so holding it already costs nothing.
        if let refusal = lockRefusal(lock.acquire(name: "the menu-bar app")) {
            startupProblem = .fault(refusal)
            // Put the switch back. One that reads on while nothing is happening is a
            // lie, and the refusal is easy to miss if the control still looks engaged.
            // Not persisted: the user's real preference outlives whatever else happens
            // to hold the devices right now.
            desiredOn = false
            return
        }

        do {
            let session = try RenderSession(bufferFrames: 256,
                                            sampleRate: 44100,
                                            tableURL: nil)
            // Before taking anything over: a previous run may have died holding the
            // system output, and that is silence the user is sitting in right now.
            session.repairRoutingIfNeeded()
            try session.start()
            self.session = session
            pausedSince = nil
            startupProblem = nil
            append(session.drainMessages())
        } catch let error as SessionStartupError {
            // Reported, not logged and forgotten: with the buds off this is the whole
            // explanation for why nothing is happening.
            startupProblem = StartupProblem(error)
        } catch {
            startupProblem = .fault("\(error)")
        }
    }

    private func tearDown() {
        if let session {
            session.stop()
            // stop() announces when it could not give the output back to the device it
            // took it from, and this is the last moment anything can read that.
            append(session.drainMessages())
        }
        session = nil
        pausedSince = nil
        pendingVolume = nil
        pendingVolumeSetAt = nil
        snapshot = SessionSnapshot()
    }

    // MARK: Plumbing

    private func append(_ messages: [SessionMessage]) {
        log = capped(log, adding: messages, limit: Self.logLimit)
    }

    private func rescheduleTimer() {
        // 25 Hz is the rate BUILD_SPEC §5 Stage 2 specifies for the sensor.
        let wanted = (session != nil || visibleSurfaces > 0) ? 0.04 : 1.0
        guard timer?.timeInterval != wanted else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: wanted, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Keeps ticking while a menu is tracking, which is exactly when the popover is
        // open and the numbers are being watched.
        RunLoop.main.add(timer!, forMode: .common)
    }
}
