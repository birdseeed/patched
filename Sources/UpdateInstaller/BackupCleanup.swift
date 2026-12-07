import Foundation

/// What `UpdateInstaller.deleteBackups(olderThan:)` did.
public struct BackupCleanupResult: Sendable, Equatable {
    /// Backup folders removed (not counting app folders removed once empty).
    public var deletedCount: Int
    public var freedBytes: Int64
    /// Paths that should have been removed but could not be.
    public var failedPaths: [String]
    /// A journal could not be read or an update, roll back or recovery was not finished, so nothing (or, for a
    /// per-app lock, nothing of that app) was deleted.
    public var skippedBecauseBusy: Bool

    public init(deletedCount: Int = 0, freedBytes: Int64 = 0, failedPaths: [String] = [], skippedBecauseBusy: Bool = false) {
        self.deletedCount = deletedCount; self.freedBytes = freedBytes
        self.failedPaths = failedPaths; self.skippedBecauseBusy = skippedBecauseBusy
    }
}

extension UpdateInstaller {
    /// How many apps have a listed backup, and the size on disk of everything in the backups folder (symlinks are
    /// never followed). Walks the whole folder, so call it off the main thread.
    public func backupUsage() -> (apps: Int, bytes: Int64) {
        let apps = Set(backups().map(\.bundleID)).count
        let bytes = FileSafety.boundedTreeScan(locations.backups, maxBytes: Int64.max, maxEntries: Int.max).bytes
        return (apps, bytes)
    }

    /// Deletes backups: all of them with `nil`, otherwise those made before `cutoff` (a backup whose date cannot be
    /// read is aged by its folder's modification time). Only folders directly under `<backups>/<bundle ID>/` go, each through `FileSafety.removeTree`.
    ///
    /// Nothing is deleted while any journal cannot be read or any transaction is not finished, and a folder a journal
    /// still names (`backupDir`, `restoredFrom`) is kept unless that journal is `finished`. An app that another
    /// Patched run holds is skipped. Hidden entries (`.partial-*`, `.superseded-*`) are never touched on their own.
    /// An app's folder is removed once nothing is left in it.
    public func deleteBackups(olderThan cutoff: Date?) -> BackupCleanupResult {
        var result = BackupCleanupResult()
        let listing = store.all()
        guard listing.unreadable.isEmpty, listing.journals.allSatisfy({ $0.isTerminal }) else {
            result.skippedBecauseBusy = true
            return result
        }
        var referenced = Set<String>()
        for journal in listing.journals where journal.phase != .finished {
            for path in [journal.backupDir, journal.restoredFrom].compactMap({ $0 }) {
                referenced.insert(FileSafety.lexicallyNormalised(path))
            }
        }
        let root = locations.backups
        for id in ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted() where BundleFacts.isSafeBundleID(id) {
            let appFolder = root + "/" + id
            guard let info = FileSafety.lstatInfo(appFolder), FileSafety.isDirectory(info),
                  (try? FileSafety.requireNoSymlinks(appFolder)) != nil else {
                // A symlink (or anything but a plain folder) where an app's folder should be is never entered.
                if FileSafety.lstatInfo(appFolder) != nil { result.failedPaths.append(appFolder) }
                continue
            }
            let lock: AppLock
            do { lock = try AppLock(directory: locations.transactions, bundleID: id) }
            catch InstallRefusal.busy { result.skippedBecauseBusy = true; continue }
            catch { result.failedPaths.append(appFolder); continue }
            withExtendedLifetime(lock) {
                for name in ((try? FileManager.default.contentsOfDirectory(atPath: appFolder)) ?? []).sorted() where !name.hasPrefix(".") {
                    let folder = appFolder + "/" + name
                    guard !referenced.contains(FileSafety.lexicallyNormalised(folder)) else { continue }
                    if let cutoff, let made = Self.backupDate(of: folder), made >= cutoff { continue }
                    let bytes = FileSafety.boundedTreeScan(folder, maxBytes: Int64.max, maxEntries: Int.max).bytes
                    if (try? FileSafety.removeTree(folder, within: root)) != nil {
                        result.deletedCount += 1; result.freedBytes += bytes
                    } else {
                        result.failedPaths.append(folder)
                    }
                }
                if ((try? FileManager.default.contentsOfDirectory(atPath: appFolder)) ?? ["."]).isEmpty,
                   (try? FileSafety.removeTree(appFolder, within: root)) == nil {
                    result.failedPaths.append(appFolder)
                }
            }
        }
        return result
    }

    /// When a backup was made: `createdAt` from its `backup.json`, or, for Patched's own self-update backups
    /// (`previous-*`, which have no record), the folder's modification time. The same applies to a record whose date cannot be read. nil: the folder cannot be
    /// read, which counts as old.
    static func backupDate(of folder: String) -> Date? {
        if let data = FileSafety.readSmallFile(folder + "/backup.json", limit: 64 * 1024),
           let record = try? JSONDecoder().decode(BackupRecord.self, from: data) {
            if let date = parseBackupDate(record.createdAt) { return date }
        }
        // No readable record (Patched's own `previous-*` backups have none): the folder's modification time, so a backup is
        // never treated as old just because its record cannot be read.
        guard let info = FileSafety.lstatInfo(folder) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    }

    /// The format `TransactionJournal.now()` writes (ISO 8601, whole seconds); fractional seconds are accepted too.
    static func parseBackupDate(_ text: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
