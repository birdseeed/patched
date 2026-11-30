import Foundation
import Darwin
@_spi(Testing) import UpdateInstaller

private func tempFolder() throws -> String {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("single-instance-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return try FileSafety.realPath(base.path).unwrapChecked()
}

private func isAcquired(_ outcome: SingleInstanceLock.Outcome) -> Bool { if case .acquired = outcome { return true }; return false }
private func isHeld(_ outcome: SingleInstanceLock.Outcome) -> Bool { if case .heldByAnother = outcome { return true }; return false }
private func isFailed(_ outcome: SingleInstanceLock.Outcome) -> Bool { if case .failed = outcome { return true }; return false }

func registerSingleInstanceChecks() {
    check("single instance: a second claim is refused until the first is released, then succeeds") {
        let dir = try tempFolder() + "/state"
        defer { SingleInstanceLock.releaseForTesting(); try? FileManager.default.removeItem(atPath: (dir as NSString).deletingLastPathComponent) }
        try expect(isAcquired(SingleInstanceLock.acquire(in: dir)), "first acquire")
        // flock belongs to the open file description, so a separate open in this process is a real second claim.
        try expect(isHeld(SingleInstanceLock.acquire(in: dir)), "second acquire while held")
        try expectEqual(FileSafety.mode(dir + "/" + SingleInstanceLock.fileName), 0o600, "lock file mode")
        SingleInstanceLock.releaseForTesting()
        try expect(isAcquired(SingleInstanceLock.acquire(in: dir)), "acquire after release")
    }
    check("single instance: a symlink at the lock path is refused") {
        let dir = try tempFolder()
        defer { SingleInstanceLock.releaseForTesting(); try? FileManager.default.removeItem(atPath: dir) }
        try "x".write(toFile: dir + "/target", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: dir + "/" + SingleInstanceLock.fileName, withDestinationPath: dir + "/target")
        try expect(isFailed(SingleInstanceLock.acquire(in: dir)), "symlink followed")
    }
    // Decision logic with a fake clock: `sleep` advances time, so no check really waits.
    final class Clock: @unchecked Sendable {
        var t = Date(timeIntervalSince1970: 1_000_000)
        func now() -> Date { t }
        func sleep(_ s: TimeInterval) { t = t.addingTimeInterval(s) }
        func elapsed(_ since: Date) -> TimeInterval { t.timeIntervalSince(since) }
    }
    check("single instance: a relaunch takes the lock once the previous copy has exited") {
        let c = Clock(), start = c.t
        let decision = SingleInstanceLock.admit(
            previousAlive: { c.elapsed(start) < 1 },
            tryLock: { c.elapsed(start) >= 1.2 ? .acquired : .heldByAnother }, now: c.now, sleep: c.sleep)
        try expectEqual(decision, .acquired, "decision")
    }
    check("single instance: a relaunch keeps waiting while the previous copy lives, however long") {
        let c = Clock(), start = c.t
        let decision = SingleInstanceLock.admit(
            previousAlive: { c.elapsed(start) < 90 },
            tryLock: { c.elapsed(start) >= 90 ? .acquired : .heldByAnother }, now: c.now, sleep: c.sleep)
        try expectEqual(decision, .acquired, "past the old 35 s window")
    }
    check("single instance: a relaunch hands over when another copy holds the lock after the previous one is gone") {
        let c = Clock(), start = c.t
        let decision = SingleInstanceLock.admit(previousAlive: { false }, tryLock: { .heldByAnother }, now: c.now, sleep: c.sleep)
        try expectEqual(decision, .handOver, "decision")
        try expect(c.elapsed(start) >= 2 && c.elapsed(start) < 3, "grace was \(c.elapsed(start))s")
        try expectEqual(SingleInstanceLock.admit(previousAlive: nil, tryLock: { .heldByAnother }, now: c.now, sleep: c.sleep), .handOver, "normal launch")
    }
    check("single instance: a relaunch exits quietly when the previous copy is still alive at the cap") {
        let c = Clock(), start = c.t
        let decision = SingleInstanceLock.admit(previousAlive: { true }, tryLock: { .heldByAnother }, now: c.now, sleep: c.sleep, cap: 300)
        try expectEqual(decision, .quietExit, "decision")
        try expect(c.elapsed(start) >= 300 && c.elapsed(start) < 301, "cap was \(c.elapsed(start))s")
        try expectEqual(SingleInstanceLock.admit(previousAlive: { false }, tryLock: { .failed("x") }, now: c.now, sleep: c.sleep), .failed("x"), "failure continues")
    }
    check("single instance: a relaunch waits for the previous copy to exit even when the lock is free") {
        // A previous copy from before this lock (or whose lock failed) holds nothing, but must still be gone first.
        let c = Clock(), start = c.t
        var triedWhileAlive = false
        let decision = SingleInstanceLock.admit(
            previousAlive: { c.elapsed(start) < 5 },
            tryLock: { if c.elapsed(start) < 5 { triedWhileAlive = true }; return .acquired }, now: c.now, sleep: c.sleep)
        try expectEqual(decision, .acquired, "decision")
        try expect(!triedWhileAlive, "took the lock while the previous copy was still running")
        try expect(c.elapsed(start) >= 5, "waited only \(c.elapsed(start))s")
    }
}
