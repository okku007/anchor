import CoreAudio
import Foundation
import AnchorLatency
import AnchorRender
import AnchorTracking

/// Collects samples for the §3.3 calibration sweep.
///
/// Eight seconds is BUILD_SPEC §3.3's window. Only the render loop touches the
/// samples, but the deadline and the array live together so the loop has one thing
/// to hold and one thing to clear.
private final class CalibrationRun {
    private var samples: [Quaternion] = []
    let deadline: Date

    init(seconds: Double) {
        deadline = Date().addingTimeInterval(seconds)
    }

    func add(_ q: Quaternion) {
        samples.append(q)
    }

    func collected() -> [Quaternion] {
        samples
    }
}

/// Messages from the tracker's thread, drained by the render loop.
///
/// Announcements arrive on the tracker's own thread. Printing there would interleave
/// with the status line mid-escape-sequence, so they are queued and printed from the
/// one thread that owns the terminal.
private final class MessageQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.withLock { messages.append(message) }
    }

    func drain() -> [String] {
        lock.withLock {
            let drained = messages
            messages.removeAll(keepingCapacity: true)
            return drained
        }
    }
}

/// The latest output-device change seen on the HAL's watch queue, consumed by
/// the render loop.
///
/// Only the newest one is kept: a reconnect emits several device-list events in
/// a row, and the loop's job is to act on where things ended up, not to replay
/// the sequence.
private final class DeviceChangeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: OutputDeviceChange?

    func set(_ change: OutputDeviceChange) { lock.withLock { pending = change } }

    func take() -> OutputDeviceChange? {
        lock.withLock {
            let was = pending
            pending = nil
            return was
        }
    }
}

/// Roll about the forward axis, in degrees.
///
/// On the status line deliberately: BUILD_SPEC §3.3's failure mode is spurious roll
/// during yaw turns, so bad or stale calibration becomes something you can watch
/// climb rather than something you vaguely feel as a tilted image.
///
/// Negated, like the yaw and pitch beside it, so the numbers describe the head's own
/// motion rather than the counter-rotating world. Stage 1 printed head angles and an
/// unannounced sign flip between stages would make two runs impossible to compare.
private func rollDegrees(_ q: Quaternion) -> Float {
    let up = rotateIntoHead(conjugate(q), Vector3(x: 0, y: 0, z: 1))
    return -atan2(up.y, up.z) * 180 / .pi
}

/// The render core: the engine, the head tracker, calibration, and the recovery
/// paths, with no terminal anywhere in it.
///
/// Everything here used to live inside `runRender`, interleaved with raw-mode
/// termios, key parsing and a `usleep` loop. The app needs all of the first list and
/// none of the second, so the two were separated rather than duplicated — a second
/// copy of the device-loss recovery is exactly the kind of thing that drifts and then
/// gets debugged twice.
///
/// **Control thread only.** Not `Sendable`, deliberately: it owns raw pointers the
/// audio thread reads, an engine whose start/stop have no synchronisation of their
/// own, and mutable recovery state. The two callbacks it installs (the HAL's device
/// watcher and the tracker's announcements) capture a lock-guarded box each and never
/// touch `self`, which is what keeps those threads out of everything else here.
///
/// `tick()` is the whole periodic body. Call it about 25 times a second — the rate
/// BUILD_SPEC §5 Stage 2 specifies for the sensor — and it returns a snapshot instead
/// of drawing one, so a terminal can format it and a UI can diff it.
public final class RenderSession {

    // MARK: Owned for the session's lifetime

    /// Held because `makeBinauralState` keeps a raw pointer into this table's payload
    /// and does not retain it.
    private let table: HRIRTable
    private let handoff: OrientationHandoff
    private let renderState: UnsafeMutablePointer<BinauralState>
    private let engine: PassthroughEngine
    private let tracker: HIDHeadTracker
    private let messages = MessageQueue()
    private let deviceChange = DeviceChangeBox()
    private let calibrationURL: URL
    /// The output device as first discovered. The engine's own copy is replaced on a
    /// reconnect; this one is kept for the UID the Bluetooth cycle needs, which the
    /// reconnect does not change.
    private let outputDevice: AudioDeviceInfo
    /// Task 8 switches the system output onto BlackHole and puts it back; both need
    /// the UID rather than the ID, because IDs do not survive a reconnect.
    private let blackHoleUID: String
    /// Resolved per device and again after every reconnect: a new AudioObjectID
    /// carries no promise that the exposure is the same as the old one's.
    private var outputVolumeControl: VolumeControl = .unsupported
    private var systemVolumeControl: VolumeControl = .unsupported
    private var volumeThrottle = VolumeWriteThrottle()
    /// Volume is read on a slower clock than the tick. Every other thing `tick()`
    /// touches is in-process, and this file's policy is that a HAL lookup does not
    /// belong on a 25 Hz path. Five times a second is far below what anyone can see
    /// on a slider.
    private var lastVolumeRead = Date.distantPast
    private var lastOutputVolume: Double?
    private var lastSystemVolume: Double?
    /// Coupled to `AppModel.volumeEchoSettle` (0.3 s), which must stay longer than one
    /// read period plus a tick or the slider snaps back to a pre-write value when the
    /// finger lifts. Raising this without raising that breaks the slider silently.
    private static let volumeReadInterval: TimeInterval = 0.2
    /// `lazy` because `defaultRoutingMarkerURL()` creates the Application Support
    /// directory as a side effect of answering. A stored-property default would run
    /// that in the init prologue — before the table, device and HFP guards below — so
    /// a run that dies on "Required devices missing" would leave a directory behind
    /// that it never wrote anything into. Control thread only, like everything else
    /// here, so `lazy`'s lack of synchronisation costs nothing.
    private lazy var markerStore = RoutingMarkerStore(url: defaultRoutingMarkerURL())

    // MARK: Front-end facing identity

    public let inputName: String
    public let outputName: String
    /// The HRIR subject the table was measured on, for the front-end to name.
    public let hrirSubject: String

    /// The single-writer orientation slot the renderer reads.
    ///
    /// Exposed because a front-end may own a second orientation source — the render
    /// command's keyboard A/B does — and `OrientationHandoff` is a POD struct of
    /// pointers, so handing it out costs nothing. Anything that publishes into it must
    /// first take ownership with `setSource(.keyboard)`: the handoff has exactly one
    /// writer, and `setSource` is what stops the sensor being the other one.
    public var orientationHandoff: OrientationHandoff { handoff }

    // MARK: Mutable session state

    private var pending: [SessionMessage] = []
    private var source: OrientationSource = .sensor
    private var bypassOn = false
    private var correction = Quaternion.identity
    private var calibrationLabel = "none"
    private var calibrationRun: CalibrationRun?
    // Matching is asynchronous; the announcer's couple of seconds of grace is long
    // enough that a present tracker has always arrived, and short enough to be an
    // answer rather than a silence the user has to interpret.
    private var absence = SensorAbsenceAnnouncer()
    private var startedAt = Date()
    // The user's own A/B choice, remembered across a disconnect so recovery
    // restores what they were listening to rather than silently landing them in
    // passthrough.
    private var bypassBeforeLoss = false
    private var nextReacquire = Date.distantPast
    private var lastReacquireError: String?
    // Non-nil while a `requestReconnect` link cycle is in flight. The verdict is read
    // on this thread once the deadline passes, so no tracker or engine state is read
    // off-thread.
    private var reconnectDeadline: Date?
    private var sensorBeforeReconnect = false
    /// True once `stop()` has run, until the next `start()`.
    ///
    /// `stop()` is called twice on an ordinary quit: once by the front-end, and once
    /// by `deinit` as the safety net for a session that is simply dropped. Everything
    /// it does today is separately idempotent, but that is luck rather than design —
    /// anything added inside it later inherits the double call. The system-output
    /// restore is the case that makes this matter: the second one would fire after the
    /// front-end has finished and the user may already have chosen an output device
    /// themselves, silently overriding them. Gate the method, not the things in it.
    private var stopped = false

    // MARK: Construction

    /// Resolves the table and the devices, builds the renderer and the engine, and
    /// loads any saved calibration. Nothing starts until `start()`.
    ///
    /// Throws rather than exits so a front-end can decide what a missing device means
    /// — the CLI turns each case back into the exit code it has always used.
    public init(bufferFrames: UInt32,
                sampleRate: Double,
                tableURL: URL?,
                sourceAzimuthsDeg: [Float] = [-30, 30],
                installsSafetyTrap: Bool = true,
                loadsSavedCalibration: Bool = true) throws {
        // Table first: a missing resource should fail before any device is touched.
        guard let resolvedTableURL = tableURL ?? hrirResourceURL() else {
            throw SessionStartupError.hrirTableMissing
        }
        let table: HRIRTable
        do {
            table = try HRIRTable(contentsOf: resolvedTableURL)
        } catch {
            throw SessionStartupError.hrirTableUnreadable("\(error)")
        }
        guard table.header.sampleRate == sampleRate else {
            throw SessionStartupError.hrirSampleRateMismatch(tableRate: table.header.sampleRate,
                                                             sessionRate: sampleRate)
        }

        guard let blackHoleIn = DeviceDiscovery.find(nameContains: "BlackHole",
                                                     scope: kAudioObjectPropertyScopeInput),
              let output = DeviceDiscovery.find(nameContains: "WF-1000XM5",
                                                scope: kAudioObjectPropertyScopeOutput) else {
            throw SessionStartupError.devicesMissing
        }
        let hfpStatus = checkHFP(output)
        if hfpStatus != .ok {
            throw SessionStartupError.handsFreeProfile(output.name, hfpStatus)
        }

        let handoff = makeOrientationHandoff()
        let renderState = makeBinauralState(table: table, handoff: handoff,
                                            sourceAzimuthsDeg: sourceAzimuthsDeg,
                                            maxFrames: Int(bufferFrames))

        // Calibration is loaded before any device work so a rejected file is reported
        // while the terminal is still in a normal state.
        var correction = Quaternion.identity
        var calibrationLabel = "none"
        var startupMessages: [SessionMessage] = []
        let calibrationURL = defaultCalibrationURL()
        if loadsSavedCalibration {
            do {
                let saved = try loadCalibration(from: calibrationURL)
                correction = yawCorrection(forAxis: saved.axis)
                calibrationLabel = saved.savedAt
                startupMessages.append(SessionMessage(text: """
                Using saved calibration from \(saved.savedAt). \
                If the buds sit differently today, press c to recalibrate.
                """))
            } catch CalibrationStoreError.unreadable {
                // No saved calibration yet is the normal first run, not an error.
            } catch {
                startupMessages.append(SessionMessage(text: "\(error)"))
            }
        }

        let engine: PassthroughEngine
        do {
            engine = try PassthroughEngine(input: blackHoleIn, output: output,
                                           bufferFrames: bufferFrames,
                                           sampleRate: sampleRate,
                                           render: renderState)
        } catch {
            // Nothing else is initialised yet, so `deinit` will not run — release the
            // two allocations by hand on the way out.
            destroyBinauralState(renderState)
            destroyOrientationHandoff(handoff)
            throw SessionStartupError.engineUnavailable("\(error)")
        }

        if installsSafetyTrap { engine.installSafetyTrap() }

        self.table = table
        self.handoff = handoff
        self.renderState = renderState
        self.engine = engine
        self.calibrationURL = calibrationURL
        self.outputDevice = output
        self.blackHoleUID = blackHoleIn.uid
        self.inputName = blackHoleIn.name
        self.outputName = output.name
        self.hrirSubject = table.header.subject
        self.correction = correction
        self.calibrationLabel = calibrationLabel
        self.pending = startupMessages

        // The sensor is the default source when present. `setSource` switches. Only
        // one source publishes at a time, because the handoff is single-writer.
        let tracker = HIDHeadTracker(handoff: handoff)
        tracker.correction = correction
        tracker.publishesOrientation = true
        let messages = self.messages
        tracker.onAction = { action in
            guard case .announce(let message) = action else { return }
            messages.append(message)
        }
        self.tracker = tracker

        // After the engine exists, because these read from the IDs it holds.
        outputVolumeControl = DeviceVolume.control(of: engine.outputDeviceID)
        systemVolumeControl = DeviceVolume.control(of: engine.inputDeviceID)
    }

    deinit {
        // Order matters: the output IOProc renders through `renderState`, so IO has to
        // be down before it is freed.
        stop()
        destroyBinauralState(renderState)
        destroyOrientationHandoff(handoff)
    }

    // MARK: Lifecycle

    public var isRunning: Bool { engine.isRunning }

    /// Whether the system is currently playing into BlackHole.
    ///
    /// Matched on the name as well as our own UID because the user may have a
    /// different BlackHole variant selected than the one we render from — a 16ch
    /// device is just as silent to sit on as the 2ch one we opened.
    private func systemOutputIsBlackHole() -> Bool {
        guard let current = SystemOutput.currentUID() else { return false }
        return current == blackHoleUID || current.localizedCaseInsensitiveContains("blackhole")
    }

    /// Output-capable devices, by UID. Read fresh at each call because the whole point
    /// is that the set changes underneath us.
    private func availableOutputUIDs() -> [String] {
        DeviceDiscovery.all().filter { $0.outputChannels > 0 }.map(\.uid)
    }

    /// For the announcement only. Falls back to the UID, which is ugly but true.
    private func nameOfOutput(uid: String) -> String {
        DeviceDiscovery.all().first(where: { $0.uid == uid })?.name ?? uid
    }

    /// Call once before `start()`. If a previous run died without restoring the system
    /// output, the user is sitting in silence with BlackHole selected and nothing on
    /// screen explaining it. Repair that before taking anything over again.
    public func repairRoutingIfNeeded() {
        switch routingRepair(marker: markerStore.load(),
                             engineRunning: engine.isRunning,
                             currentOutputIsBlackHole: systemOutputIsBlackHole()) {
        case .nothingToDo:
            break
        case .restore(let uid):
            // The same fallback as `stop()`, for the same reason: the remembered
            // device is usually the earbuds, and a previous run that died while they
            // were connected leaves this launch trying to restore something that is
            // no longer here. Leaving the user on BlackHole is silence they did not
            // ask for and cannot explain.
            if let target = restoreTarget(markedUID: uid,
                                          availableOutputUIDs: availableOutputUIDs(),
                                          blackHoleUID: blackHoleUID),
               SystemOutput.set(uid: target) {
                if target == uid {
                    say("restored the system output a previous run left on BlackHole")
                } else {
                    say("a previous run left the output on BlackHole and the device it "
                        + "came from is gone, so it went to \(nameOfOutput(uid: target))")
                }
                markerStore.clear()
            }
            // Nothing settable at all keeps the marker: with no audible device on the
            // machine there is nowhere to go, and a later launch can still put the
            // remembered one back.
        case .clearStaleMarker:
            markerStore.clear()
        }
    }

    public func start() throws {
        // Re-arms `stop()`. Set before the engine, not after, so a `start()` that
        // throws half way still leaves a `stop()` able to tear down what did come up.
        stopped = false
        do {
            try engine.start()
        } catch {
            throw SessionStartupError.engineUnavailable("\(error)")
        }

        // Routing is taken over once the engine is actually up: a start that throws
        // must not leave the user on a silent BlackHole to discover for themselves.
        //
        // Within the takeover the order is the other way round — marker to disk first,
        // switch second. A crash between the two costs nothing, while the reverse
        // order strands the user with no record of what to restore.
        //
        // Nothing to do if they were already on BlackHole: they put themselves there,
        // so there is no previous device of ours to remember or to give back.
        if let previous = SystemOutput.currentUID(), previous != blackHoleUID {
            try? markerStore.save(RoutingMarker(previousDeviceUID: previous))
            SystemOutput.set(uid: blackHoleUID)
        }

        tracker.start()

        // BUILD_SPEC §5.5 item 4: the buds vanishing from CoreAudio is a separate
        // failure from the sensor vanishing, and a real disconnect causes both.
        let deviceChange = self.deviceChange
        engine.onOutputDeviceChanged = { change in deviceChange.set(change) }
        engine.watchForDeviceLoss()

        startedAt = Date()
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        engine.stop()
        tracker.stop()

        // Give the output back. The `stopped` gate above is what makes this safe to
        // have here: `deinit` calls `stop()` too, and a second restore would fire
        // after the front-end had finished, silently overriding an output device the
        // user may have chosen in the meantime.
        //
        // The marker survives a failed restore, for the same reason as in
        // `repairRoutingIfNeeded`: the device being absent now does not mean it will
        // be absent at the next launch.
        if let marker = markerStore.load(),
           let target = restoreTarget(markedUID: marker.previousDeviceUID,
                                      availableOutputUIDs: availableOutputUIDs(),
                                      blackHoleUID: blackHoleUID),
           SystemOutput.set(uid: target) {
            if target != marker.previousDeviceUID {
                say("the device you were on is gone, so the output went to \(nameOfOutput(uid: target))")
            }
            // Cleared even when we fell back, because this was a clean exit: leaving
            // the marker would make the next launch treat it as a crash to repair.
            markerStore.clear()
        }
    }

    // MARK: Messages

    /// Everything the session has to say since the last call, in the order it was
    /// said. Never printed from inside the session: announcements arrive on the
    /// tracker's thread, and only the caller knows what else is on screen.
    public func drainMessages() -> [SessionMessage] {
        let drained = pending
        pending.removeAll(keepingCapacity: true)
        return drained
    }

    private func say(_ text: String,
                     _ placement: SessionMessage.Placement = .replacingCurrentLine) {
        pending.append(SessionMessage(text: text, placement: placement))
    }

    // MARK: Controls

    public func recenter() {
        tracker.recenter()
    }

    public func setBypass(_ on: Bool) {
        bypassOn = on
        AnchorRender.setBypass(renderState, on)
        // Set while the output device is away, this is the choice the user wants when
        // audio comes back — otherwise recovery would restore the setting from before
        // the disconnect and look like the request was ignored.
        if !engine.isRunning { bypassBeforeLoss = bypassOn }
    }

    /// The current A/B position, which the session changes on its own across a device
    /// loss and recovery. A front-end that toggles must read it from here rather than
    /// from a mirror of its own.
    public var isBypassed: Bool { bypassOn }

    public func setSource(_ newSource: OrientationSource) {
        source = newSource
        // Hand the handoff over before the caller's next publish, so the two
        // sources never write in the same instant.
        tracker.publishesOrientation = newSource == .sensor
        if newSource == .sensor { tracker.recenter() }
        if calibrationRun != nil {
            // Switching away mid-sweep would leave the correction stuck at
            // identity with nothing collecting samples.
            calibrationRun = nil
            tracker.correction = correction
            say("calibration abandoned — source switched", .newLine)
        }
    }

    /// Both binaural sources at once, in degrees of azimuth. Elevation stays at 0, as
    /// Stage 1's CLI has always passed.
    public func setSourceAzimuths(left: Float, right: Float) {
        setSourceAzimuth(renderState, 0, left, 0)
        setSourceAzimuth(renderState, 1, right, 0)
    }

    public func beginCalibration() {
        if source == .keyboard {
            say("calibration needs the sensor — press k first", .newLine)
        } else {
            // Collect RAW relative quaternions: §3.3 solves for the axis
            // in sensor coordinates, so any correction already in force must
            // come off first or the solver sees data it has already fixed.
            tracker.correction = .identity
            calibrationRun = CalibrationRun(seconds: 8)
            say("calibrating: turn your head left and right for 8 seconds", .newLine)
        }
    }

    /// Queued rather than written straight through: a slider drag would otherwise
    /// put an AVRCP command on the Bluetooth link per view update.
    public func setOutputVolume(_ value: Double) {
        volumeThrottle.request(clampVolume(value))
    }

    /// BUILD_SPEC §5.5 as amended: the buds sometimes reconnect without
    /// advertising the head-tracker node, and nothing on this side can
    /// make them. Cycling the link is the one lever we have.
    ///
    /// On its own thread, because the cycle blocks for several seconds and
    /// `tick()` is what performs audio recovery and feeds the status line. Blocking
    /// here would freeze both for exactly the window in which the audio device
    /// disappears and comes back.
    public func requestReconnect() {
        if reconnectDeadline != nil {
            say("reconnect already in progress")
        } else if let address = bluetoothAddress(fromDeviceUID: outputDevice.uid) {
            sensorBeforeReconnect = tracker.isConnected
            reconnectDeadline = Date().addingTimeInterval(15)
            say("reconnecting the buds — audio will stop for a few seconds")
            Thread.detachNewThread { cycleBluetoothLink(address: address) }
        } else {
            say("\(outputDevice.name) has no Bluetooth address — cannot reconnect")
        }
    }

    // MARK: Diagnostics the front-end reports at the end of a run

    public var frameOverflows: UInt64 { binauralFrameOverflows(renderState) }
    public var filterChanges: UInt64 { binauralFilterChanges(renderState) }

    // MARK: The periodic body

    /// One 25 Hz step: the calibration sweep, device loss and recovery, the queued
    /// announcements, and the snapshot. Everything that used to sit between reading
    /// keys and drawing the status line.
    public func tick() -> SessionSnapshot {
        if source == .sensor, let run = calibrationRun {
            // During a calibration sweep the sensor still drives the renderer; the
            // samples are collected from the same stream.
            //
            // `beginCalibration` set tracker.correction to identity before this began,
            // so these samples are RAW relative quaternions. Solving §3.3's axis from
            // already-corrected data would find a near-vertical axis, produce a
            // near-identity correction, and silently throw away the real tilt.
            run.add(readOrientation(handoff))
            if Date() >= run.deadline {
                calibrationRun = nil
                do {
                    let axis = try solveYawAxis(run.collected())
                    correction = yawCorrection(forAxis: axis)
                    tracker.correction = correction
                    let formatter = DateFormatter()
                    formatter.dateFormat = "d MMM"
                    let label = formatter.string(from: Date())
                    try saveCalibration(axis, savedAt: label, to: calibrationURL)
                    calibrationLabel = label
                    say("calibration complete — saved", .newLine)
                } catch {
                    // Restore whatever correction was in force before the attempt;
                    // a failed calibration must not leave the renderer uncorrected.
                    tracker.correction = correction
                    say("\(error)", .newLine)
                }
            }
        }

        // Handled here rather than in the watcher's callback so the bypass state, the
        // snapshot and the front-end's A/B control cannot disagree about what the
        // renderer is doing — and because taking IO down and putting it back up
        // belongs on one thread, which is this one.
        if let change = deviceChange.take() {
            if change == .gone, engine.isRunning {
                // Stop rather than merely bypass. Bypass only changes what the
                // output proc computes, and by this point that proc is bound to a
                // device ID that no longer exists; leaving the input proc running
                // would also fill a ring nothing is draining.
                bypassBeforeLoss = bypassOn
                engine.stop()
                // The ID this control was resolved for is gone, and the HAL recycles IDs. Both
                // reads and the write short-circuit on `.unsupported`, so this also stops the
                // traffic and blanks the reading while the device is away.
                outputVolumeControl = .unsupported
                lastVolumeRead = .distantPast
                bypassOn = true
                AnchorRender.setBypass(renderState, true)
                say("output device disappeared — audio paused; reconnect the buds")
            }
            // Any change means the retry below should not sit out its interval.
            nextReacquire = .distantPast
        }

        // The recovery itself. A reconnect gives the buds a NEW AudioObjectID, so
        // the only way back is to re-resolve by UID and build fresh IOProcs.
        //
        // Retried on a timer instead of purely on the listener's callback because
        // the buds routinely come back on HFP, or mid sample-rate change, and turn
        // usable a second or two later with no further device-list event to notice
        // it by.
        if !engine.isRunning, Date() >= nextReacquire {
            nextReacquire = Date().addingTimeInterval(1)
            do {
                if try engine.reacquireOutput() {
                    // The buds came back under a new AudioObjectID. The old control
                    // referred to a device that no longer exists.
                    outputVolumeControl = DeviceVolume.control(of: engine.outputDeviceID)
                    lastVolumeRead = .distantPast
                    bypassOn = bypassBeforeLoss
                    AnchorRender.setBypass(renderState, bypassOn)
                    lastReacquireError = nil
                    say("output device back — audio resumed")
                }
            } catch {
                // The same failure repeats every second while the buds sit in HFP.
                // Say it once, and again only if it changes.
                let text = "\(error)"
                if text != lastReacquireError {
                    lastReacquireError = text
                    say(text)
                }
            }
        }

        // Queued rather than emitted from the tracker's thread: appending allocates
        // and takes a lock, so it happens here on the control thread and never in an
        // IOProc. The counters below are atomics the audio thread writes and this
        // call reads.
        for message in messages.drain() {
            say(message)
        }

        // Design spec §5.4's two "where did the sensor go" messages. They belong
        // here rather than in the tracker because only this level can compare the HID
        // state against whether the audio device is still present — which is exactly
        // what separates another device taking the sensor over multipoint from the
        // buds being switched off. Multipoint suppresses the HID node while audio
        // keeps working, and it is the first thing to suspect when tracking never
        // starts.
        //
        // `engine.isRunning`, not a HAL lookup: this runs 25 times a second, and
        // `DeviceDiscovery.deviceExists` enumerates and describes every device in
        // the system on each call. The engine already tracks exactly this, kept
        // current by the device listener and by `reacquireOutput()` above.
        let trackerState = tracker.state

        // The reconnect verdict. Deliberately reported from the observed state
        // afterwards rather than from whether the IOBluetooth calls returned success:
        // the link coming back and the head tracker coming back are different
        // questions, and only the second one is why anyone asked.
        if let deadline = reconnectDeadline, Date() >= deadline {
            reconnectDeadline = nil
            let outcome = reconnectOutcome(sensorBefore: sensorBeforeReconnect,
                                           sensorAfter: tracker.isConnected,
                                           audioAfter: engine.isRunning)
            say(outcome.message)
        }

        if let message = absence.update(state: trackerState,
                                        audioAlive: engine.isRunning,
                                        at: Date().timeIntervalSince(startedAt)) {
            say(message)
        }

        // Negated: `rotateIntoHead` reports where the world went, and the world
        // counter-rotates. Stage 1 printed head angles, so these stay head angles.
        let orientation = readOrientation(handoff)
        let (azimuth, elevation) = angles(rotateIntoHead(orientation, Vector3(x: 1, y: 0, z: 0)))

        // One write at most per interval, from the one thread that owns HAL work.
        if let value = volumeThrottle.flush(now: Date()) {
            DeviceVolume.write(engine.outputDeviceID, control: outputVolumeControl, value)
        }

        var snapshot = SessionSnapshot()
        snapshot.inputName = inputName
        snapshot.outputName = outputName
        snapshot.tracking = trackerState
        snapshot.reportsPerSecond = tracker.reportsPerSecond
        snapshot.yawDegrees = -(azimuth > 180 ? azimuth - 360 : azimuth)
        snapshot.pitchDegrees = -elevation
        snapshot.rollDegrees = rollDegrees(orientation)
        snapshot.bypassed = bypassOn
        snapshot.source = source
        snapshot.engineRunning = engine.isRunning
        snapshot.underruns = engine.stats.underruns
        snapshot.rtTotal = engine.safetyViolations
        // Read every tick so a front-end that quits has the figure from before
        // `stop()` re-baselines the rendering window.
        snapshot.rtWhileRendering = engine.violationsWhileRendering
        snapshot.outputRestarts = engine.outputRestarts
        // Single property reads against IDs the engine already holds. Deliberately not
        // DeviceDiscovery.all(), which describes every device in the system — and rate
        // limited besides, because a HAL round-trip does not belong on the tick at all.
        let volumeNow = Date()
        if volumeNow.timeIntervalSince(lastVolumeRead) >= Self.volumeReadInterval {
            lastVolumeRead = volumeNow
            lastOutputVolume = DeviceVolume.read(engine.outputDeviceID,
                                                 control: outputVolumeControl).map(Double.init)
            lastSystemVolume = DeviceVolume.read(engine.inputDeviceID,
                                                 control: systemVolumeControl).map(Double.init)
        }
        snapshot.outputVolume = lastOutputVolume
        snapshot.systemVolume = lastSystemVolume
        snapshot.calibrationLabel = calibrationLabel
        snapshot.calibratingSecondsRemaining = calibrationRun.map {
            max(0, $0.deadline.timeIntervalSinceNow)
        }
        return snapshot
    }
}
