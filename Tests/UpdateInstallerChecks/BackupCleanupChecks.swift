import Foundation
import Darwin
import UpdateInstaller

// `deleteBackups(olderThan:)` and `backupUsage()` over temporary folders only.

private let isoNow = ISO8601DateFormatter().string(from: Date())
private let isoOld = "2020-01-02T03:04:05Z"

/// A backup folder with a valid `backup.json` and a payload of `size` bytes inside the app bundle.
@discardableResult
private func makeBackup(_ box: Sandbox, id: String = bundleID, name: String, createdAt: String, size: Int = 4096,
                        record: Bool = true) throws -> String {
    let folder = box.locations.backups + "/" + id + "/" + name
    try FileSafety.makePrivateDirectory(folder + "/Example.app/Contents")
    try Data(repeating: 0x62, count: size).write(to: URL(fileURLWithPath: folder + "/Example.app/Contents/payload"))
    if record {
        let fields: [String: String] = ["bundleID": id, "teamID": teamA, "appName": "Example.app", "shortVersion": name,
                                        "build": "1", "originalPath": box.apps + "/Example.app", "createdAt": createdAt]
        try FileSafety.writeAtomically(JSONSerialization.data(withJSONObject: fields), to: folder + "/backup.json")
    }
    return folder
}

private func writeJournal(_ box: Sandbox, id: String, phase: TransactionJournal.Phase, backupDir: String? = nil,
                          restoredFrom: String? = nil) throws {
    try FileSafety.makePrivateDirectory(box.locations.transactions)
    var journal = TransactionJournal(id: id, kind: restoredFrom == nil ? .update : .rollback, phase: phase, bundleID: bundleID,
        teamID: teamA, targetPath: box.apps + "/Example.app", stagingDir: box.apps + "/.staging", restoredFrom: restoredFrom,
        backupDir: backupDir, createdAt: isoNow, updatedAt: isoNow)
    try JournalStore(directory: box.locations.transactions).write(&journal)
}

private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

func registerBackupCleanupChecks() {
    check("backup cleanup: usage counts apps with a listed backup and the bytes on disk") {
        let box = try Sandbox()
        try makeBackup(box, name: "1.0", createdAt: isoOld, size: 200_000)
        try makeBackup(box, id: "test.other.App", name: "3.0", createdAt: isoOld, size: 100_000)
        try makeBackup(box, id: "test.third.App", name: "9.0", createdAt: isoOld, record: false)
        let usage = installer(box).backupUsage()
        try expectEqual(usage.apps, 2, "the folder with no backup.json is not a listed backup")
        try expect(usage.bytes >= 300_000, "bytes \(usage.bytes)")
        try expectEqual(installer(Sandbox()).backupUsage().apps, 0)
        try expectEqual(installer(Sandbox()).backupUsage().bytes, 0)
    }
    check("backup cleanup: nil deletes every backup, reports bytes and removes empty app folders") {
        let box = try Sandbox()
        try makeBackup(box, name: "1.0", createdAt: isoOld, size: 200_000)
        try makeBackup(box, name: "2.0", createdAt: isoNow, size: 100_000)
        try makeBackup(box, id: "test.other.App", name: "3.0", createdAt: isoNow)
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let result = installer(box).deleteBackups(olderThan: nil)
        try expectEqual(result.deletedCount, 3)
        try expect(result.freedBytes >= 300_000, "freed \(result.freedBytes)")
        try expect(result.failedPaths.isEmpty && !result.skippedBecauseBusy, "\(result)")
        try expect((try FileManager.default.contentsOfDirectory(atPath: box.locations.backups)).isEmpty, "app folders left")
        try expectEqual(installer(box).backups().count, 0)
    }
    check("backup cleanup: a cutoff deletes only older backups; an unreadable date falls back to the folder time") {
        let box = try Sandbox()
        let old = try makeBackup(box, name: "1.0", createdAt: isoOld)
        let fresh = try makeBackup(box, name: "2.0", createdAt: isoNow)
        let garbled = try makeBackup(box, name: "0.5", createdAt: "last Tuesday")
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        let result = installer(box).deleteBackups(olderThan: cutoff)
        try expectEqual(result.deletedCount, 1)
        try expect(!exists(old), "old backup kept")
        try expect(exists(garbled + "/Example.app"), "a backup with an unreadable date was deleted although its folder is new")
        try expect(exists(fresh + "/Example.app"), "fresh backup deleted")
        try expect(exists(box.locations.backups + "/" + bundleID), "app folder with a backup left was removed")
    }
    check("backup cleanup: Patched's own self-update backup is aged by its folder time") {
        let box = try Sandbox()
        let folder = try makeBackup(box, id: "im.patched.app", name: "previous-abc", createdAt: "", record: false)
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let keep = installer(box).deleteBackups(olderThan: Date().addingTimeInterval(-7 * 86_400))
        try expectEqual(keep.deletedCount, 0)
        try expect(exists(folder), "a new self-update backup was deleted")
        try expectEqual(installer(box).deleteBackups(olderThan: Date.distantFuture).deletedCount, 1)
        try expect(!exists(box.locations.backups + "/im.patched.app"), "empty app folder kept")
    }
    for phase in [TransactionJournal.Phase.staging, .prepared, .swapped, .swapBack, .backingUp, .backedUp, .cleanupPending] {
        check("backup cleanup: deletes nothing while a \(phase.rawValue) journal exists") {
            let box = try Sandbox()
            let kept = try makeBackup(box, name: "1.0", createdAt: isoOld)
            let other = try makeBackup(box, id: "test.other.App", name: "3.0", createdAt: isoOld)
            try writeJournal(box, id: "busy", phase: phase, backupDir: kept)
            let result = installer(box).deleteBackups(olderThan: nil)
            try expect(result.skippedBecauseBusy, "not reported busy")
            try expectEqual(result.deletedCount, 0)
            try expect(exists(kept) && exists(other), "a backup was deleted")
        }
    }
    check("backup cleanup: an unreadable journal stops everything") {
        let box = try Sandbox()
        let folder = try makeBackup(box, name: "1.0", createdAt: isoOld)
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        try FileSafety.writeAtomically(Data("broken".utf8), to: box.locations.transactions + "/broken.json")
        let result = installer(box).deleteBackups(olderThan: nil)
        try expect(result.skippedBecauseBusy && result.deletedCount == 0 && exists(folder), "\(result)")
    }
    check("backup cleanup: a finished journal does not protect its backup") {
        let box = try Sandbox()
        let folder = try makeBackup(box, name: "1.0", createdAt: isoOld)
        try writeJournal(box, id: "done", phase: .finished, backupDir: folder, restoredFrom: folder)
        let result = installer(box).deleteBackups(olderThan: nil)
        try expect(!result.skippedBecauseBusy && result.deletedCount == 1 && !exists(folder), "\(result)")
    }
    check("backup cleanup: a folder a reverted journal still names is kept, the rest goes") {
        let box = try Sandbox()
        let named = try makeBackup(box, name: "1.0", createdAt: isoOld)
        let restored = try makeBackup(box, name: "0.9", createdAt: isoOld)
        let free = try makeBackup(box, name: "0.8", createdAt: isoOld)
        try writeJournal(box, id: "reverted", phase: .reverted, backupDir: named, restoredFrom: restored)
        let result = installer(box).deleteBackups(olderThan: nil)
        try expect(!result.skippedBecauseBusy && result.deletedCount == 1, "\(result)")
        try expect(exists(named) && exists(restored) && !exists(free), "wrong folders deleted")
    }
    check("backup cleanup: a symlinked app folder is refused and its target left alone") {
        let box = try Sandbox()
        try FileSafety.makePrivateDirectory(box.locations.backups)
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let outside = box.root + "/outside"
        try FileSafety.makePrivateDirectory(outside + "/1.0/Example.app")
        try Data("keep".utf8).write(to: URL(fileURLWithPath: outside + "/1.0/backup.json"))
        try FileManager.default.createSymbolicLink(atPath: box.locations.backups + "/" + bundleID, withDestinationPath: outside)
        let result = installer(box).deleteBackups(olderThan: nil)
        try expectEqual(result.deletedCount, 0)
        try expectEqual(result.failedPaths, [box.locations.backups + "/" + bundleID])
        try expect(exists(outside + "/1.0/backup.json"), "the link was followed")
    }
    check("backup cleanup: hidden leftovers in a kept backup, and beside backups, are not touched") {
        let box = try Sandbox()
        let fresh = try makeBackup(box, name: "2.0", createdAt: isoNow)
        let old = try makeBackup(box, name: "1.0", createdAt: isoOld)
        try FileSafety.makePrivateDirectory(fresh + "/.partial-x")
        try FileSafety.makePrivateDirectory(box.locations.backups + "/" + bundleID + "/.superseded-y")
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let result = installer(box).deleteBackups(olderThan: Date().addingTimeInterval(-86_400))
        try expectEqual(result.deletedCount, 1)
        try expect(!exists(old) && exists(fresh + "/.partial-x"), "partial copy removed from a kept backup")
        // With everything deleted, a partial copy goes with its backup, but one beside the backups stays.
        try expectEqual(installer(box).deleteBackups(olderThan: nil).deletedCount, 1)
        try expect(!exists(fresh), "backup kept")
        try expect(exists(box.locations.backups + "/" + bundleID + "/.superseded-y"), "hidden folder deleted")
    }
    check("backup cleanup: an app held by another run is skipped") {
        let box = try Sandbox()
        let folder = try makeBackup(box, name: "1.0", createdAt: isoOld)
        let other = try makeBackup(box, id: "test.other.App", name: "3.0", createdAt: isoOld)
        try FileSafety.makePrivateDirectory(box.locations.transactions)
        let held = try AppLock(directory: box.locations.transactions, bundleID: bundleID)
        let result = installer(box).deleteBackups(olderThan: nil)
        withExtendedLifetime(held) {}
        try expect(result.skippedBecauseBusy && result.deletedCount == 1, "\(result)")
        try expect(exists(folder) && !exists(other), "wrong app skipped")
    }
}
