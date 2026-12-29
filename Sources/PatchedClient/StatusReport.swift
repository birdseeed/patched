import Foundation
import SwiftUI
import UpdateInstaller
import UpdateSources

// The status report: what an organisation's MDM can collect about this Mac's app updates. Written only while the
// managed preference `StatusReport` is true, to one JSON file in this user's Application Support folder. Patched never
// sends it: a script the organisation runs through its own MDM reads the file (examples in docs/organisations/).
//
// It names only the apps with an update outstanding, never the whole list of installed apps, and no file paths. The
// user could change the file, so it is information for the organisation, never proof, and Patched trusts nothing in it
// beyond when an update was first outstanding.

public struct StatusReport: Codable, Equatable, Sendable {
    /// Why an update has not been installed.
    public enum State: String, Codable, Sendable, CaseIterable {
        /// Installs at the next Update All or automatic run.
        case available
        /// Inside the wait for new versions.
        case waiting
        /// Stopped by the organisation's `AppPolicies`.
        case held
        /// The person using the Mac chose to skip this version.
        case skipped
        /// Patched may not replace the app without an administrator.
        case needsAdmin
        /// A new major version, which someone must choose to install.
        case majorUpgrade
        /// The Mac App Store installs it.
        case appStore
        /// Patched found a newer version but cannot install it from that source.
        case manual
    }

    public struct App: Codable, Equatable, Sendable {
        public let name: String
        public let bundleID: String?
        public let installed: String
        public let latest: String?
        public let state: State
        public let securityFix: Bool
        /// When Patched on this Mac first reported this app as behind, at the version still installed.
        public let outstandingSince: Date
    }

    public struct Counts: Codable, Equatable, Sendable {
        /// Apps whose last check got an answer, with or without an update.
        public var checked = 0
        public var outstanding = 0
        public var security = 0
        public var available = 0, waiting = 0, held = 0, skipped = 0, needsAdmin = 0, majorUpgrade = 0, appStore = 0, manual = 0
        /// Apps Patched has no update source for.
        public var noSource = 0
        /// Apps this person hid in Patched, which it does not check.
        public var hidden = 0
        public var checkFailed = 0
    }

    public struct Run: Codable, Equatable, Sendable {
        public let at: Date
        public let outcome: String
        public let updated: Int
        public let failed: Int
    }

    public static let currentSchema = 1

    public let schema: Int
    public let patchedVersion: String?
    public let generatedAt: Date
    /// The last check that reached the network.
    public let lastCheckAt: Date?
    /// The last automatic or manual run, whichever is newer.
    public let lastRun: Run?
    public let counts: Counts
    /// The earliest `outstandingSince`; absent when nothing is outstanding.
    public let oldestOutstandingSince: Date?
    /// What is wrong with the organisation's app policies.
    public let policyProblems: [String]
    public let apps: [App]

    static func state(of row: AppUpdateRow) -> State? {
        switch row.status {
        case .held: return .held
        case .skipped: return .skipped
        case .appStoreUpdate: return .appStore
        case .notInstallable, .packageUnsupported: return .manual
        case .updateAvailable:
            if row.isMajorUpgrade { return .majorUpgrade }
            if row.needsManualAdmin || row.privilege != .standard { return .needsAdmin }
            return row.isWaiting ? .waiting : .available
        case .pending, .upToDate, .noSource, .refused, .needsRecheck: return nil
        }
    }

    /// `previous`: the report this one replaces, for when each update was first outstanding and the last check time.
    static func make(rows: [AppUpdateRow], now: Date, checkedAt: Date?, lastRun: HistoryRun?, policies: AppPolicies,
                     fixes: SecurityFixList, patchedVersion: String?, previous: StatusReport?) -> StatusReport {
        var counts = Counts(), apps: [App] = []
        for row in rows {
            guard let state = state(of: row) else {
                switch row.status {
                case .noSource: if row.isIgnored { counts.hidden += 1 } else { counts.noSource += 1 }
                case .upToDate: counts.checked += 1
                default: counts.checkFailed += 1
                }
                continue
            }
            var security = row.fastLane != nil
            if let outcome = row.outcome, case .updateAvailable(let offer) = outcome.result {
                security = security || offer.critical || fixes.isSecurityFix(bundleID: outcome.app.bundleID,
                    installed: outcome.app.shortVersion, offered: offer.displayVersion)
            }
            let installed = row.installedDisplayVersion ?? row.installedVersion
            // Two copies of one app at one version count from the earlier sighting. A time in the future (the clock was
            // set back) starts again.
            let earlier = previous?.apps.filter { $0.bundleID == row.bundleID && $0.name == row.name && $0.installed == installed }
                .map(\.outstandingSince).min()
            apps.append(App(name: row.name, bundleID: row.bundleID, installed: installed, latest: row.latestVersion, state: state,
                            securityFix: security, outstandingSince: min(earlier ?? now, now)))
            counts.checked += 1; counts.outstanding += 1
            if security { counts.security += 1 }
            switch state {
            case .available: counts.available += 1
            case .waiting: counts.waiting += 1
            case .held: counts.held += 1
            case .skipped: counts.skipped += 1
            case .needsAdmin: counts.needsAdmin += 1
            case .majorUpgrade: counts.majorUpgrade += 1
            case .appStore: counts.appStore += 1
            case .manual: counts.manual += 1
            }
        }
        let run = lastRun.map { run in
            Run(at: run.finishedAt, outcome: run.outcome.rawValue, updated: run.items.filter { $0.result == .updated }.count,
                failed: run.items.filter { $0.result == .failed }.count)
        }
        return StatusReport(schema: currentSchema, patchedVersion: patchedVersion, generatedAt: now,
                            lastCheckAt: checkedAt ?? previous?.lastCheckAt, lastRun: run, counts: counts,
                            oldestOutstandingSince: apps.map(\.outstandingSince).min(), policyProblems: policies.problems, apps: apps)
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// nil for anything that is not a report of this schema.
    public static func parse(_ data: Data) -> StatusReport? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let report = try? decoder.decode(StatusReport.self, from: data), report.schema == currentSchema else { return nil }
        return report
    }

    /// Plain lines for `patched status`.
    public var listing: [String] {
        let time = ISO8601DateFormatter()
        var lines = ["Last check: " + (lastCheckAt.map(time.string(from:)) ?? "none yet"),
                     "\(counts.checked) apps checked, \(counts.outstanding) with updates outstanding, \(counts.security) of them security fixes."]
        for app in apps {
            lines.append("  \(app.name) \(app.installed) -> \(app.latest ?? "?"): \(app.state.rawValue)" + (app.securityFix ? ", security fix" : "")
                         + ", since \(time.string(from: app.outstandingSince))")
        }
        return lines
    }
}

/// Keeps the report file in step with the managed preference: written while it is on, removed when it is not.
@MainActor public final class StatusReporter {
    /// The managed-preference key (for `im.patched.app`): a boolean. Anything but true writes nothing.
    public nonisolated static let managedKey = "StatusReport"
    public nonisolated static let fileName = "status-report.json"
    nonisolated static let maxBytes = 4 * 1024 * 1024

    private let folder: String
    private let managed: ManagedPreferences
    private let patchedVersion: String?
    private let now: () -> Date

    @_spi(Testing) public init(folder: String, managed: ManagedPreferences, patchedVersion: String?, now: @escaping () -> Date = { Date() }) {
        self.folder = folder; self.managed = managed; self.patchedVersion = patchedVersion; self.now = now
    }

    /// nil under the test tripwire, or when this user has no home folder.
    public static func system(patchedVersion: String?) -> StatusReporter? {
        guard !RealStateTripwire.isActive, let folder = try? InstallerLocations.patchedSupportFolder() else { return nil }
        return StatusReporter(folder: folder, managed: ManagedPreferences(), patchedVersion: patchedVersion)
    }

    public nonisolated static func isOn(_ managed: ManagedPreferences = ManagedPreferences()) -> Bool { managed.bool(managedKey) == .value(true) }
    public var isOn: Bool { Self.isOn(managed) }
    var path: String { folder + "/" + Self.fileName }

    /// The report in `folder`, or nil when there is none that can be read.
    public nonisolated static func read(folder: String) -> StatusReport? {
        let path = folder + "/" + fileName
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size <= maxBytes,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return StatusReport.parse(data)
    }

    /// A report that cannot be written is left as it was: its old check time tells the organisation so.
    func write(rows: [AppUpdateRow], checkedAt: Date?, lastRun: HistoryRun?, policies: AppPolicies, fixes: SecurityFixList) {
        guard isOn else { remove(); return }
        let report = StatusReport.make(rows: rows, now: now(), checkedAt: checkedAt, lastRun: lastRun, policies: policies, fixes: fixes,
                                       patchedVersion: patchedVersion, previous: Self.read(folder: folder))
        guard let data = try? report.json() else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? FileSafety.writeAtomically(data, to: path)
    }

    /// Also called at launch and after an offline check, so a report the organisation no longer wants doesn't linger.
    func removeUnlessOn() { if !isOn { remove() } }

    private func remove() {
        guard FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Settings > Updates, only on a Mac whose organisation set app policies or the status report: what they are, in plain
/// words, for the person using the Mac.
struct OrganisationSettingsSection: View {
    @ObservedObject var controller: AppUpdatesController

    static let reportText = String(localized: "Your organisation can see which of your apps need updates. Patched keeps that list in a file on this Mac and sends nothing itself.")

    var body: some View {
        let policies = controller.organisationPolicies
        let reports = controller.statusReporter?.isOn == true
        if !policies.policies.isEmpty || !policies.problems.isEmpty || reports {
            Section(header: Text("Your organisation")) {
                ForEach(Array(policies.policies.enumerated()), id: \.offset) { _, policy in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: Self.line(policy, name: controller.rows.first { $0.bundleID == policy.bundleID }?.name))
                        if let reason = policy.reason { Text(verbatim: reason).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(policies.problems.enumerated()), id: \.offset) { _, problem in
                    Text(verbatim: problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if reports {
                    Text(verbatim: Self.reportText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func line(_ policy: AppPolicy, name: String?) -> String {
        let app = name ?? policy.bundleID
        guard let version = policy.maxVersionText else { return String(localized: "\(app) is not updated") }
        return String(localized: "\(app) is updated up to version \(version)")
    }
}
