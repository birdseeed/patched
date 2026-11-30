import Foundation
import Darwin

/// Keeps one Patched running per user. Two copies (a second path, `open -n`, a direct exec) would each run the
/// background schedule against the same per-user state, so the app takes this lock before it starts.
///
/// The lock is an exclusive `flock` on a file in Patched's state folder. The descriptor is never closed: the
/// kernel drops the lock when the process exits or crashes, so there is no stale lock to clean up.
public enum SingleInstanceLock {
    public static let fileName = "instance.lock"

    public enum Outcome: Sendable {
        case acquired
        case heldByAnother
        case failed(String)
    }

    /// Descriptors kept open for the life of the process (and by tests, until `releaseForTesting`).
    nonisolated(unsafe) private static var held: [Int32] = []
    private static let heldGuard = NSLock()

    /// One attempt. Creates `directory` (mode 0700) when it is missing. Refuses a symlink at the lock path.
    public static func acquire(in directory: String) -> Outcome {
        do { try FileSafety.makePrivateDirectory(directory) }
        catch { return .failed(String(describing: error)) }
        let path = directory + "/" + fileName
        // O_NOFOLLOW: a symlink planted at the lock path is refused rather than followed. O_CLOEXEC: the
        // self-update relaunch must not inherit the lock, or the new copy could never take it.
        // O_NONBLOCK keeps a FIFO planted at the path from hanging the launch.
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed("could not open \(path): \(String(cString: strerror(errno)))") }
        var info = stat()
        guard fstat(fd, &info) == 0, FileSafety.isRegular(info), info.st_uid == geteuid(), info.st_nlink == 1 else {
            close(fd)
            return .failed("\(path) is not a regular file owned by this user")
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            // The file could have been swapped between open and lock; a lock on an unlinked or replaced
            // file would not exclude anyone.
            guard let now = FileSafety.lstatInfo(path), now.st_dev == info.st_dev, now.st_ino == info.st_ino else {
                close(fd)
                return .failed("\(path) changed while it was being locked")
            }
            heldGuard.withLock { held.append(fd) }
            return .acquired
        }
        let code = errno
        close(fd)
        return code == EWOULDBLOCK ? .heldByAnother : .failed("could not lock \(path): \(String(cString: strerror(code)))")
    }

    public enum Admission: Sendable, Equatable {
        case acquired
        /// The lock could not be taken for an unexpected reason: the caller logs it and carries on.
        case failed(String)
        /// Another copy holds the lock and is not the one being replaced: hand over to it.
        case handOver
        /// The copy being replaced is still alive after `cap`: leave it running and exit quietly.
        case quietExit
    }

    /// Decides whether this launch may run. A normal launch (`previousAlive == nil`) tries once. A launch that
    /// replaces `previous` after a self-update first waits for that process to exit, up to `cap`, so two copies
    /// never touch state at once even when the old one holds no lock (a build from before this lock, or one whose
    /// lock failed), and the user is never left with no copy. Then it allows `grace` for the lock; a lock still
    /// held after that belongs to some other copy. Clock, sleep and probes are injected for checks.
    public static func admit(previousAlive: (() -> Bool)?, tryLock: () -> Outcome,
                             now: () -> Date = Date.init, sleep: (TimeInterval) -> Void = { usleep(UInt32($0 * 1_000_000)) },
                             cap: TimeInterval = 300, grace: TimeInterval = 2) -> Admission {
        if let previousAlive {
            let start = now()
            while previousAlive() {
                if now().timeIntervalSince(start) >= cap { return .quietExit }
                sleep(0.1)
            }
        }
        let goneAt = now()
        while true {
            switch tryLock() {
            case .acquired: return .acquired
            case .failed(let reason): return .failed(reason)
            case .heldByAnother: break
            }
            if previousAlive == nil || now().timeIntervalSince(goneAt) >= grace { return .handOver }
            sleep(0.1)
        }
    }

    /// Closes every lock this process holds. Checks only; the app holds its lock until it exits.
    @_spi(Testing) public static func releaseForTesting() {
        heldGuard.withLock {
            for fd in held { close(fd) }
            held.removeAll()
        }
    }
}
