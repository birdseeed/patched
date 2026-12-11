import Foundation
import Combine
import UpdateSources

// "Wait before installing new versions": a new version of an app is left alone by Update All and automatic updates
// until this Mac has known about it for the chosen number of days (1 by default), so a broken release can be pulled
// before it reaches anyone. Patched's own self-update has always waited a day; this is the same idea for apps, and it
// works like an MDM deferral. The wait counts from when Patched first saw that exact version (path, version and build),
// on this Mac's clock: no date from a feed is trusted.
//
// Nothing ever waits behind a click: the row's Update Now installs straight away. Two signals skip the wait, because
// they come from someone who knows: the developer marking the release critical in their Sparkle feed
// (`UpdateOffer.critical`), and Patched's signed security fix list (`SecurityFixList`). Release notes are never read
// for words like "security": that is too easy to get wrong both ways.

/// Why an update skips the wait.
public enum AppUpdateFastLane: Equatable, Sendable {
    /// The developer marks the release critical in their Sparkle feed.
    case critical
    /// Patched's signed security fix list names this release.
    case securityFix

    /// The row's note.
    public var text: String {
        switch self {
        case .critical: return String(localized: "The developer marks this update as critical, so it installs without waiting.")
        case .securityFix: return String(localized: "This update fixes a security problem, so it installs without waiting.")
        }
    }
}

/// The choices and timing rule. Pure, so a fake clock can drive it.
public enum AppUpdateWaitRule {
    /// Off, 1 day, 3 days, 7 days.
    public static let choices = [0, 1, 3, 7]
    public static let defaultDays = 1
    /// What an organisation may set (`AppUpdateWaitDays`). A value outside the choices is shown as it is.
    public static let managedRange = 0...30

    public static func title(_ days: Int) -> String {
        switch days {
        case 0: return String(localized: "Don't wait")
        case 1: return String(localized: "1 day")
        default: return String(localized: "\(days) days")
        }
    }

    /// When an update first seen at `firstSeen` may be installed without a click.
    public static func waitEnds(firstSeen: Date, days: Int) -> Date {
        firstSeen.addingTimeInterval(TimeInterval(max(0, days)) * 86_400)
    }

    /// The sighting to keep for an update seen at `now`: the first one, unless it is in the future (the clock was set
    /// back), when the wait starts again from now rather than stretching out of reach.
    public static func observe(_ recorded: Date?, now: Date) -> Date {
        guard let recorded, recorded <= now else { return now }
        return recorded
    }
}

/// What Patched remembers about the wait for this user.
@MainActor public protocol AppUpdateWaitStoring: AnyObject {
    /// The user's choice in days. nil: never chosen, so the default applies.
    var days: Int? { get set }
    /// When this Mac first saw each update on offer, by `AvailableUpdate.key`.
    var sightings: [String: Date] { get set }
}

/// In memory only: fixtures, and any run under the test tripwire.
@MainActor public final class MemoryAppUpdateWaitStore: AppUpdateWaitStoring {
    public var days: Int?
    public var sightings: [String: Date] = [:]
    public init(days: Int? = nil) { self.days = days }
}

/// UserDefaults-backed. Under the test tripwire it keeps everything in memory instead.
@MainActor public final class DefaultsAppUpdateWaitStore: AppUpdateWaitStoring {
    private static let daysKey = "im.patched.appUpdateWaitDays"
    private static let sightingsKey = "im.patched.appUpdateSightings"
    private let memory = MemoryAppUpdateWaitStore()
    private var useMemory: Bool { RealStateTripwire.isActive }
    public init() {}
    public var days: Int? {
        get { useMemory ? memory.days : UserDefaults.standard.object(forKey: Self.daysKey) as? Int }
        set {
            if useMemory { memory.days = newValue; return }
            if let newValue { UserDefaults.standard.set(newValue, forKey: Self.daysKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.daysKey) }
        }
    }
    /// Stored as seconds since 1970 by key. A value that cannot be read is no sightings: every update starts its wait.
    public var sightings: [String: Date] {
        get {
            if useMemory { return memory.sightings }
            guard let raw = UserDefaults.standard.dictionary(forKey: Self.sightingsKey) else { return [:] }
            return raw.compactMapValues { value -> Date? in
                guard let seconds = value as? Double, seconds.isFinite else { return nil }
                return Date(timeIntervalSince1970: seconds)
            }
        }
        set {
            if useMemory { memory.sightings = newValue; return }
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.sightingsKey); return }
            UserDefaults.standard.set(newValue.mapValues { $0.timeIntervalSince1970 }, forKey: Self.sightingsKey)
        }
    }
}

/// The effective wait: the user's choice, or an organisation's `AppUpdateWaitDays`, and the sightings it counts from.
@MainActor public final class AppUpdateWaitSettings: ObservableObject {
    /// The managed-preference key (for `im.patched.app`): an integer number of days, 0 to 30. 0 turns the wait off.
    public static let managedKey = "AppUpdateWaitDays"
    public static let detailText = String(localized: "Update All and automatic updates leave a new version alone until Patched has known about it this long, so a broken release can be pulled first. Updates the developer marks critical, and known security fixes, don't wait. Update Now on an app always installs it straight away.")
    /// An organisation set a value Patched could not use: the default wait applies, locked.
    public static let invalidNote = String(localized: "Your organisation set a wait Patched could not use, so Patched waits 1 day.")

    @Published public private(set) var days = AppUpdateWaitRule.defaultDays
    @Published public private(set) var locked = false
    @Published public private(set) var managedValueIgnored = false

    private let store: any AppUpdateWaitStoring
    private let managed: ManagedPreferences

    public init(store: any AppUpdateWaitStoring, managed: ManagedPreferences) {
        self.store = store; self.managed = managed
        refresh()
    }

    public static func system() -> AppUpdateWaitSettings {
        AppUpdateWaitSettings(store: DefaultsAppUpdateWaitStore(), managed: ManagedPreferences())
    }

    /// Reads the stored choice and the managed preference again.
    public func refresh() {
        switch managed.integer(Self.managedKey, in: AppUpdateWaitRule.managedRange) {
        case .value(let value): set(days: value, locked: true, ignored: false)
        // An organisation meant to control this, so it stays locked, at the default rather than off.
        case .invalid: set(days: AppUpdateWaitRule.defaultDays, locked: true, ignored: true)
        case .notManaged:
            let stored = store.days.flatMap { AppUpdateWaitRule.choices.contains($0) ? $0 : nil } ?? AppUpdateWaitRule.defaultDays
            set(days: stored, locked: false, ignored: false)
        }
    }

    private func set(days: Int, locked: Bool, ignored: Bool) {
        if self.days != days { self.days = days }
        if self.locked != locked { self.locked = locked }
        if managedValueIgnored != ignored { managedValueIgnored = ignored }
    }

    /// A user change. Ignored while an organisation manages the key, or for a value that is not one of the choices.
    public func setDays(_ value: Int) {
        refresh()
        guard !locked, AppUpdateWaitRule.choices.contains(value) else { return }
        store.days = value; refresh()
    }

    /// The first time this Mac saw the update `key`, recording `now` if it is new. Recorded whatever the setting, so
    /// turning the wait on later counts from the real first sighting.
    func firstSeen(_ key: String, now: Date) -> Date {
        var sightings = store.sightings
        let kept = AppUpdateWaitRule.observe(sightings[key], now: now)
        if sightings[key] != kept { sightings[key] = kept; store.sightings = sightings }
        return kept
    }

    /// After a check: forget updates no longer on offer, so a release that is pulled and comes back waits again.
    func keepSightings(only keys: Set<String>) {
        let sightings = store.sightings
        let kept = sightings.filter { keys.contains($0.key) }
        if kept.count != sightings.count { store.sightings = kept }
    }

    var sightings: [String: Date] { store.sightings }
}
