import Foundation
import Combine
import UpdateSources

// "Keep backups": how long Patched keeps the version an update replaced. The default keeps today's behaviour (one
// backup per app, replaced at that app's next update) and never deletes anything extra. The other choices let the
// controller delete older backups after a check, an update run or a single update (see
// `AppUpdatesController.applyBackupRetention`); the installer decides what is safe to delete.

public enum BackupRetention: String, CaseIterable, Sendable {
    case untilNextUpdate, thirtyDays, sevenDays, dontKeep

    public static let `default` = BackupRetention.untilNextUpdate

    public var title: String {
        switch self {
        case .untilNextUpdate: return String(localized: "Until the app's next update")
        case .thirtyDays: return String(localized: "For 30 days")
        case .sevenDays: return String(localized: "For 7 days")
        case .dontKeep: return String(localized: "Don't keep")
        }
    }

    /// Backups made before this date are deleted by the cleanup. nil: no cleanup at all (the default).
    /// `Date.distantFuture` (Don't keep) matches every backup.
    public func cutoff(now: Date) -> Date? {
        switch self {
        case .untilNextUpdate: return nil
        case .thirtyDays: return now.addingTimeInterval(-30 * 86_400)
        case .sevenDays: return now.addingTimeInterval(-7 * 86_400)
        case .dontKeep: return Date.distantFuture
        }
    }
}

/// What Patched remembers about the "Keep backups" choice for this user.
@MainActor public protocol BackupRetentionStoring: AnyObject {
    var retention: BackupRetention { get set }
}

/// In memory only: fixtures, and any run under the test tripwire.
@MainActor public final class MemoryBackupRetentionStore: BackupRetentionStoring {
    public var retention: BackupRetention
    public init(retention: BackupRetention = .default) { self.retention = retention }
}

/// UserDefaults-backed. Under the test tripwire it keeps everything in memory instead.
@MainActor public final class DefaultsBackupRetentionStore: BackupRetentionStoring {
    private static let key = "im.patched.backupRetention"
    private let memory = MemoryBackupRetentionStore()
    private var useMemory: Bool { RealStateTripwire.isActive }
    public init() {}
    public var retention: BackupRetention {
        get {
            if useMemory { return memory.retention }
            return UserDefaults.standard.string(forKey: Self.key).flatMap(BackupRetention.init(rawValue:)) ?? .default
        }
        set { if useMemory { memory.retention = newValue } else { UserDefaults.standard.set(newValue.rawValue, forKey: Self.key) } }
    }
}

/// The "Keep backups" setting, for Settings and the controller.
@MainActor public final class BackupRetentionSettings: ObservableObject {
    @Published public private(set) var retention: BackupRetention
    private let store: any BackupRetentionStoring

    public init(store: any BackupRetentionStoring) {
        self.store = store
        retention = store.retention
    }

    public static func system() -> BackupRetentionSettings { BackupRetentionSettings(store: DefaultsBackupRetentionStore()) }

    public func refresh() { retention = store.retention }

    public func setRetention(_ value: BackupRetention) {
        store.retention = value
        refresh()
    }

    public static let detailText = String(localized: "Patched keeps the version it replaced so you can roll back. Each app's backup is replaced at its next update.")
}
