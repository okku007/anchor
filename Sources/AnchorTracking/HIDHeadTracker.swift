import Darwin
import Foundation
import IOKit.hid
import AnchorRender

public let xm5VendorID = 0x054C
public let xm5ProductID = 0x0E63

/// Owns the HID connection to the XM5's head tracker and publishes orientation into
/// the audio thread's handoff.
///
/// **Never snapshots the device list.** `IOHIDManagerCopyDevices().first` at launch
/// is the diagnosed root cause of the prototype's permanent hang (BUILD_SPEC §5.5):
/// the handle goes stale on disconnect, the keepalive writes into a dead handle and
/// fails silently, and nothing re-enumerates. Matching, removal and input reports are
/// all registered on the *manager*.
///
/// Runs its own thread with its own run loop. Nothing here is reachable from an
/// IOProc; the handoff is the only thing the audio thread sees.
///
/// `@unchecked Sendable` because the tracker thread mutates the session while the
/// render loop reads `state`, `reportsPerSecond` and `isConnected` for its status
/// line, and writes `correction` after a calibration. Every one of those crossings
/// goes through `lock`. The lock is never held across `onAction`, so a callback that
/// calls back in — `recenter()` from a keypress handler — cannot deadlock.
public final class HIDHeadTracker: @unchecked Sendable {
    private let handoff: OrientationHandoff
    private let manager: IOHIDManager
    private let lock = NSLock()

    /// Guarded by `lock`.
    private var session = TrackingSession()
    /// Guarded by `lock`. `nil` whenever no device is open.
    private var device: IOHIDDevice?
    /// Guarded by `lock`. Written on the tracker thread, read by `stop()`.
    private var runLoop: CFRunLoop?
    /// Guarded by `lock`. Set when `stop()` beats the thread to its run loop.
    private var stopRequested = false
    /// Guarded by `lock`.
    private var reportRate: Double = 0
    /// Guarded by `lock`. False while another source owns the handoff.
    private var publishing = true

    private var thread: Thread?

    /// Tracker thread only.
    private var previousQuaternion = Quaternion.identity
    private var previousTime: Float = 0
    private var recentReportTimes: [Double] = []

    /// IOKit keeps this pointer for as long as the callback is registered, so it
    /// cannot be an `Array`'s temporary buffer — `withUnsafeMutableBufferPointer`
    /// only guarantees the address inside the closure, and the callback fires long
    /// after it returns.
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    /// Called on the tracker's own thread. The caller is responsible for getting the
    /// message to the terminal safely.
    public var onAction: (@Sendable (TrackingAction) -> Void)?

    public var state: TrackingState { lock.withLock { session.state } }
    public var isConnected: Bool { lock.withLock { device != nil } }

    /// The yaw-axis correction. Set before or during a run; survives reconnects.
    public var correction: Quaternion {
        get { lock.withLock { session.correction } }
        set { lock.withLock { session.correction = newValue } }
    }

    /// Observed report rate, for the status line. A silently degraded link reads as
    /// sluggish tracking otherwise.
    public var reportsPerSecond: Double { lock.withLock { reportRate } }

    /// Whether reports reach the handoff.
    ///
    /// `OrientationHandoff` is single-writer, so the keyboard source and this one
    /// must never publish at once. Flipping this takes the same lock the publish
    /// itself holds, which is what makes the changeover safe rather than merely
    /// unlikely: a report already inside `inputReport` either published before the
    /// flip or sees the new value, never both.
    public var publishesOrientation: Bool {
        get { lock.withLock { publishing } }
        set { lock.withLock { publishing = newValue } }
    }

    public init(handoff: OrientationHandoff) {
        self.handoff = handoff
        self.manager = IOHIDManagerCreate(kCFAllocatorDefault,
                                          IOOptionBits(kIOHIDOptionsTypeNone))
        reportBuffer.initialize(repeating: 0, count: 64)
    }

    deinit {
        reportBuffer.deallocate()
    }

    public func start() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "anchor.headtracker"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    public func stop() {
        let runLoop: CFRunLoop? = lock.withLock {
            stopRequested = true
            return self.runLoop
        }
        // The thread has not reached its run loop yet; `run()` sees `stopRequested`
        // and returns before starting one, rather than running forever.
        guard let runLoop else { return }

        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            guard let self else { return }
            self.disarmAndClose()
            IOHIDManagerUnscheduleFromRunLoop(self.manager, runLoop,
                                              CFRunLoopMode.defaultMode.rawValue)
            CFRunLoopStop(runLoop)
        }
        CFRunLoopWakeUp(runLoop)
        lock.withLock { self.runLoop = nil }
    }

    public func recenter() {
        lock.withLock { session.recenter() }
    }

    // MARK: - Thread body

    private func run() {
        let cancelled: Bool = lock.withLock {
            runLoop = CFRunLoopGetCurrent()
            return stopRequested
        }
        guard !cancelled else { return }

        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: xm5VendorID,
            kIOHIDProductIDKey: xm5ProductID,
        ] as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HIDHeadTracker>.fromOpaque(context).takeUnretainedValue()
                .deviceMatched(device)
        }, context)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HIDHeadTracker>.fromOpaque(context).takeUnretainedValue()
                .deviceRemoved(device)
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(),
                                        CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))

        // BUILD_SPEC §2.6's keepalive: the stream stalls after ~10 s when the buds
        // are not worn, and re-arming brings it back.
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.keepalive()
        }
        RunLoop.current.add(timer, forMode: .default)

        CFRunLoopRun()
        timer.invalidate()
    }

    // MARK: - Callbacks

    private func deviceMatched(_ device: IOHIDDevice) {
        IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard verifyIdentity(device) else {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            emit(.announce("matched device is not an AndroidHeadTracker — ignoring"))
            return
        }
        // The report callback is registered per device, not on the manager: the
        // manager-level variant takes no buffer of ours, and this one is what lets a
        // single stable allocation receive every report. Matching still comes from
        // the manager, so the device list is never snapshotted (§5.5).
        IOHIDDeviceRegisterInputReportCallback(
            device, reportBuffer, 64,
            { context, _, _, _, _, report, length in
                guard let context else { return }
                Unmanaged<HIDHeadTracker>.fromOpaque(context).takeUnretainedValue()
                    .inputReport(report, length)
            }, Unmanaged.passUnretained(self).toOpaque())

        arm(device)
        let action: TrackingAction = lock.withLock {
            self.device = device
            return session.deviceMatched(at: now())
        }
        emit(action)
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        // BUILD_SPEC §5.5: close and drop the handle. Holding it open across a
        // disconnect may stop macOS tearing the connection down cleanly.
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        recentReportTimes.removeAll(keepingCapacity: true)
        let action: TrackingAction = lock.withLock {
            self.device = nil
            reportRate = 0
            return session.deviceRemoved(at: now())
        }
        emit(action)
    }

    private func inputReport(_ bytes: UnsafeMutablePointer<UInt8>, _ length: CFIndex) {
        let report: HeadTrackerReport
        do {
            report = try decodeHeadTrackerReport(bytes, Int(length))
        } catch {
            return   // a malformed report is not worth a message every 40 ms
        }

        // `stamp` is capture time, deliberately. Do NOT stamp a predicted future time
        // to "help" the audio thread interpolate: Task 3's `interpolatedOrientation`
        // owns the one-interval playout delay and expects tNext to be in the past.
        // Two components both applying a delay would double it.
        let stamp = handoffSeconds(handoff)
        let time = Double(stamp)

        recentReportTimes.append(time)
        if recentReportTimes.count > 25 { recentReportTimes.removeFirst() }
        let rate: Double
        if let first = recentReportTimes.first, recentReportTimes.count > 1, time > first {
            rate = Double(recentReportTimes.count - 1) / (time - first)
        } else {
            rate = 0
        }

        let action: TrackingAction = lock.withLock {
            reportRate = rate
            let (orientation, action) = session.received(report, at: time)
            if publishing {
                publishOrientationPair(handoff,
                                       previousQuaternion, previousTime,
                                       orientation, stamp)
            }
            // Kept current even while another source publishes. Resuming with a
            // stale `previousTime` would hand the audio thread a pair spanning the
            // whole interlude, and `interpolatedOrientation` would start that span
            // at its old endpoint — a jump backwards, then a slow crawl forwards.
            previousQuaternion = orientation
            previousTime = stamp
            return action
        }

        emit(action)
    }

    private func keepalive() {
        let (action, device): (TrackingAction, IOHIDDevice?) = lock.withLock {
            (session.tick(at: now()), self.device)
        }
        switch action {
        case .rearm:
            if let device { arm(device) }
        case .announce:
            if let device { arm(device) }
            emit(action)
        case .none:
            break
        }
    }

    // MARK: - Device protocol

    /// BUILD_SPEC §2.2: feature report 2 carries an identification string.
    private func verifyIdentity(_ device: IOHIDDevice) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64)
        // §2.3: the report ID is byte 0 of the buffer AND the reportID argument.
        buffer[0] = 2
        var length = buffer.count
        let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 2,
                                          &buffer, &length)
        guard result == kIOReturnSuccess else { return false }
        let text = String(decoding: buffer.prefix(max(0, length)), as: UTF8.self)
        return text.contains("AndroidHeadTracker")
    }

    /// BUILD_SPEC §2.4: `[0x01, 0x03]` turns streaming on at ~25 Hz. The descriptor
    /// implies the opposite polarity; empirically it is this way. Do not "fix" it.
    private func arm(_ device: IOHIDDevice) {
        var payload: [UInt8] = [0x01, 0x03]
        _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 1, &payload, 2)
    }

    private func disarmAndClose() {
        let device: IOHIDDevice? = lock.withLock {
            let open = self.device
            self.device = nil
            return open
        }
        guard let device else { return }
        var payload: [UInt8] = [0x01, 0x00]
        _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 1, &payload, 2)
        // Unhook before closing: the buffer outlives this call only until `deinit`,
        // and a report delivered after that writes into freed memory.
        IOHIDDeviceRegisterInputReportCallback(device, reportBuffer, 64, nil, nil)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func emit(_ action: TrackingAction) {
        guard action != .none else { return }
        onAction?(action)
    }

    private func now() -> Double {
        Double(handoffSeconds(handoff))
    }
}
