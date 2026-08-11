import Darwin
import Foundation

/// Who currently owns the audio devices.
public struct LockHolder: Equatable, Sendable {
    public let name: String
    public let pid: pid_t

    public init(name: String, pid: pid_t) {
        self.name = name
        self.pid = pid
    }
}

public enum LockResult: Equatable, Sendable {
    case acquired
    case heldBy(LockHolder)
    /// The lock file itself could not be opened. Distinct from being held, because the
    /// fix is completely different.
    case unavailable(String)
}

/// What to tell the user. Nil when there is nothing to say.
public func lockRefusal(_ result: LockResult) -> String? {
    switch result {
    case .acquired:
        return nil
    case .heldBy(let holder):
        return "\(holder.name) is already using the audio devices (pid \(holder.pid)). Quit it first."
    case .unavailable(let reason):
        return "Could not take the session lock: \(reason)"
    }
}

/// Beside the routing marker and the calibration, so everything this tool persists sits
/// in one directory the user can delete.
public func defaultLockURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask)[0]
        .appendingPathComponent("xm5-latency", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("session.lock")
}

/// Exactly one front-end may own the audio devices at a time.
///
/// `flock` rather than a pid file: the kernel drops it when the holder dies by any
/// means, including `kill -9`, so a crashed run cannot lock the next one out. The
/// holder's name and pid are written into the file purely so the refusal can name
/// something the user can act on.
public final class InstanceLock {
    private let url: URL
    private var descriptor: Int32 = -1

    public init(url: URL = defaultLockURL()) {
        self.url = url
    }

    deinit { release() }

    /// Idempotent, because a front-end re-checks before every session it builds and
    /// flock contends per open file description - re-opening would make this instance
    /// refuse itself and name its own pid.
    public func acquire(name: String) -> LockResult {
        guard descriptor < 0 else { return .acquired }

        let fd = open(url.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            return .unavailable(String(cString: strerror(errno)))
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let holder = readHolder(fd)
            close(fd)
            return .heldBy(holder)
        }
        descriptor = fd
        ftruncate(fd, 0)
        let stamp = "\(name)\n\(getpid())\n"
        _ = stamp.withCString { write(fd, $0, strlen($0)) }
        fsync(fd)
        return .acquired
    }

    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    /// A holder that wrote nothing readable still gets named, vaguely but honestly —
    /// "something else" beats an empty sentence.
    private func readHolder(_ fd: Int32) -> LockHolder {
        let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        let name = lines.first.map(String.init) ?? ""
        let pid = lines.count > 1 ? pid_t(lines[1]) ?? 0 : 0
        return LockHolder(name: name.isEmpty ? "something else" : name, pid: pid)
    }
}
