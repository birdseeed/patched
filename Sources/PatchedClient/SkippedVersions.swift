import Foundation
import UpdateSources

// "Skip Version 2.0": leaves one version of one app alone, for a release the user has heard is bad or doesn't want.
// The row stays listed as skipped, out of Update All, automatic updates, the counts and notifications, until the
// source offers any other version. One version is remembered for each app, by bundle ID, so every copy of the app is
// treated alike. Rolling an app back also skips the version it was rolled back from; otherwise the next automatic run
// would put the bad release straight back.

/// Where the skipped versions are kept: for each app, the version it skips (see `SkippedVersions`).
@MainActor public protocol SkippedVersionStoring: AnyObject {
    var skipped: [String: String] { get set }
}

/// In memory only: fixtures, and any run under the test tripwire.
@MainActor public final class MemorySkippedVersionStore: SkippedVersionStoring {
    public var skipped: [String: String] = [:]
    public init() {}
}

/// Patched's own preferences, read by application ID so the app and the `patched` command follow the same choices.
@MainActor public final class PreferencesSkippedVersionStore: SkippedVersionStoring {
    private static let key = "im.patched.skippedVersions" as CFString
    private static var application: CFString { SystemManagedPreferences.applicationID as CFString }
    private let memory = MemorySkippedVersionStore()
    public init() {}
    public var skipped: [String: String] {
        get {
            if RealStateTripwire.isActive { return memory.skipped }
            return CFPreferencesCopyAppValue(Self.key, Self.application) as? [String: String] ?? [:]
        }
        set {
            if RealStateTripwire.isActive { memory.skipped = newValue; return }
            CFPreferencesSetAppValue(Self.key, newValue.isEmpty ? nil : newValue as CFDictionary, Self.application)
            CFPreferencesAppSynchronize(Self.application)
        }
    }
}

/// What became of the version a roll back removed.
public enum RolledBackSkip: Equatable {
    /// It is offered again and is now skipped. The value is its display version.
    case skipped(String)
    /// The app is not offered that version (or anything else).
    case notOffered
    /// The organisation holds the update anyway.
    case held
    /// The organisation does not allow skipping.
    case notAllowed
    /// What is on offer could not be found out, so nothing was skipped.
    case unchecked

    /// The command line's note for a successful roll back, after any note the roll back already had. `removed` is the
    /// version that was rolled back from; `selector` names the app for `patched update`.
    public func commandLineNote(after existing: String?, removed: String, selector: String) -> String? {
        let extra: String?
        switch self {
        case .skipped(let version): extra = "Patched will leave \(version) alone until another version is offered; run `patched update \(selector)` to install it anyway"
        case .unchecked: extra = "could not check for updates, so \(removed) was not marked as skipped and an automatic update may install it again"
        case .notAllowed: extra = "your organisation does not allow skipping versions, so an automatic update may install \(removed) again"
        case .notOffered, .held: extra = nil
        }
        let parts = [existing, extra].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }
}

@MainActor public final class SkippedVersions {
    /// The managed-preference key (for `im.patched.app`). `false`: Skip isn't offered, and versions skipped before are
    /// offered again, so skipping can't be used to put off an update the organisation enforces. Any other value, or
    /// one of the wrong type, leaves skipping available.
    public static let managedKey = "AllowSkippingVersions"

    private let store: any SkippedVersionStoring
    private let managed: ManagedPreferences

    public init(store: any SkippedVersionStoring, managed: ManagedPreferences) { self.store = store; self.managed = managed }

    public static func system() -> SkippedVersions {
        SkippedVersions(store: PreferencesSkippedVersionStore(), managed: ManagedPreferences())
    }

    public var isAllowed: Bool { managed.bool(Self.managedKey) != .value(false) }

    /// The app, and the exact version (with its build) it is offered. nil when nothing is on offer.
    private static func entry(_ outcome: AppCheckOutcome) -> (app: String, version: String)? {
        guard case .updateAvailable(let offer) = outcome.result else { return nil }
        return (outcome.app.bundleID ?? outcome.app.path, offer.displayVersion + "\u{1F}" + (offer.buildVersion ?? ""))
    }

    /// Whether the version `outcome` offers is the one skipped for that app.
    public func isSkipped(_ outcome: AppCheckOutcome) -> Bool {
        guard isAllowed, let entry = Self.entry(outcome) else { return false }
        return store.skipped[entry.app] == entry.version
    }

    /// Skips the version `outcome` offers, in place of any version skipped for that app before.
    func skip(_ outcome: AppCheckOutcome) {
        guard isAllowed, let entry = Self.entry(outcome) else { return }
        store.skipped[entry.app] = entry.version
    }

    /// After a roll back from `removed` (a version, with its build in brackets if it has one of its own): skips that
    /// version, if it is what the app is offered again. The window and `patched rollback` both use this.
    public func skipRolledBack(_ outcome: AppCheckOutcome, from removed: String, isHeld: Bool) -> RolledBackSkip {
        switch outcome.result {
        case .refused: return .unchecked
        // Also what a check that could not reach Homebrew's cask list reports.
        case .noSource: return outcome.noSourceReason == .noPublicFeed ? .unchecked : .notOffered
        case .upToDate: return .notOffered
        case .updateAvailable(let offer):
            guard removed == offer.displayVersion || removed.hasPrefix(offer.displayVersion + " (") else { return .notOffered }
            if isHeld { return .held }
            guard isAllowed else { return .notAllowed }
            skip(outcome)
            return .skipped(offer.displayVersion)
        }
    }

    /// Rolls an app back, then checks it again and skips the version that was removed. A roll back that throws does
    /// neither. `check` returns nil when the app cannot be checked. Without `versions` (a test root) nothing is
    /// checked or skipped, and `skip` is nil.
    public static func rollBackThenSkip<Report>(versions: SkippedVersions?,
                                                rollBack: () async throws -> Report,
                                                removed: (Report) -> String,
                                                check: () async -> AppCheckOutcome?,
                                                isHeld: (AppCheckOutcome) -> Bool) async rethrows -> (report: Report, skip: RolledBackSkip?) {
        let report = try await rollBack()
        guard let versions else { return (report, nil) }
        guard let outcome = await check() else { return (report, .unchecked) }
        return (report, versions.skipRolledBack(outcome, from: removed(report), isHeld: isHeld(outcome)))
    }

    func stopSkipping(_ outcome: AppCheckOutcome) {
        guard let entry = Self.entry(outcome) else { return }
        store.skipped[entry.app] = nil
    }
}

extension AppUpdateRow {
    /// The version on offer is one the user chose to skip. `outcome` and `latestVersion` still describe it.
    public var isSkipped: Bool { status == .skipped }
    /// Shown on a skipped row whose version matters for security. Patched still leaves it alone: the user said so.
    public static let skippedSecurityText = String(localized: "The developer marks this version as critical, or it fixes a security problem. Consider updating.")
}

extension AppUpdatesController {
    /// Whether the row's menu has a Skip item at all; `canChangeSkip` says whether it is enabled right now.
    public func offersSkip(_ row: AppUpdateRow) -> Bool {
        skippedVersions?.isAllowed == true && row.hasUpdateToShow && !row.isHeld && row.latestVersion != nil && !row.isPatchedItself
    }
    public func canChangeSkip(_ row: AppUpdateRow) -> Bool { phase == .idle && !isWorking && row.activity == .idle }

    /// "3 versions skipped" for the summary, the menu and a run's history line; nil for none.
    nonisolated static func skippedNote(_ count: Int) -> String? {
        switch count {
        case 0: return nil
        case 1: return String(localized: "1 version skipped")
        default: return String(localized: "\(count) versions skipped")
        }
    }
}
