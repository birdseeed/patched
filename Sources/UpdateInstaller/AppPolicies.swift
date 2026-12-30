import Foundation
import UpdateSources

// Per-app policies: an organisation can hold a named app where it is, or pin it to a highest version. They arrive as the
// forced managed preference `AppPolicies` for `im.patched.app`, so a user cannot add, change or remove one.
//
// A held update is never installed by Patched: not by a click, Update All, an automatic run, enforced updates or the
// command line, and a security fix waits too, because holding is a decision someone made. A policy only ever stops an
// update. It never loosens a check, and it does not stop an app's own updater or the App Store.
//
// Fails safe towards holding: an entry whose bundle ID is readable but whose other values are not holds that app.

/// Bounds on what the array may contain.
public enum AppPolicyLimits {
    public static let maxEntries = 500
    public static let reasonBytes = 256
    public static let versionBytes = 64
}

/// What one policy does to its app.
public struct AppPolicy: Sendable, Equatable {
    public let bundleID: String
    /// The highest version Patched may install, as numbers: [15] allows every 15.x, [15, 2] every 15.2.x. nil: none.
    public let maxVersion: [Int]?
    /// The organisation's own words for the people using the Mac.
    public let reason: String?

    public init(bundleID: String, maxVersion: [Int]? = nil, reason: String? = nil) {
        self.bundleID = bundleID; self.maxVersion = maxVersion; self.reason = reason
    }

    public var maxVersionText: String? { maxVersion.map { $0.map(String.init).joined(separator: ".") } }

    /// "15" or "15.2.1": digits and dots only.
    static func pinVersion(_ text: String) -> [Int]? {
        guard text.utf8.count <= AppPolicyLimits.versionBytes else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in part.allSatisfy { $0.isASCII && $0.isNumber } ? Int(part) : nil }
        return numbers.count == parts.count && !numbers.isEmpty ? numbers : nil
    }

    /// Whether `version` may be installed. Only as many numbers as the pin has are compared, so a pin of 15 allows 15.9
    /// and stops at 16. A version that does not start with a number can't be compared, so it is not allowed.
    public func allows(version: String) -> Bool {
        guard let maxVersion else { return false }
        var text = Substring(version.trimmingCharacters(in: .whitespaces))
        if let first = text.first, first == "v" || first == "V" { text = text.dropFirst() }
        var numbers: [Int] = []
        while numbers.count < maxVersion.count {
            let digits = text.prefix { $0.isASCII && $0.isNumber }
            if digits.isEmpty { break }
            guard let number = Int(digits) else { return false }
            numbers.append(number)
            text = text.dropFirst(digits.count)
            guard text.first == "." else { break }
            text = text.dropFirst()
        }
        guard !numbers.isEmpty else { return false }
        for (index, limit) in maxVersion.enumerated() {
            let number = index < numbers.count ? numbers[index] : 0
            if number != limit { return number < limit }
        }
        return true
    }
}

/// Everything the organisation set for named apps, and what is wrong with it.
public struct AppPolicies: Sendable, Equatable {
    public static let preferenceKey = "AppPolicies"
    public static let none = AppPolicies(policies: [], problems: [], isManaged: false, unreadable: false)

    /// Policies in force, in the order given. An entry with a readable bundle ID and something else wrong is a hold.
    public let policies: [AppPolicy]
    /// What is wrong, one plain line per entry ("Entry 2: ...").
    public let problems: [String]
    /// The key is set on this Mac, readable or not.
    public let isManaged: Bool
    /// The value is not an array, or has too many entries, so nobody can tell which apps were meant. Automatic runs
    /// wait until it is fixed.
    public let unreadable: Bool

    public init(policies: [AppPolicy], problems: [String] = [], isManaged: Bool = true, unreadable: Bool = false) {
        self.policies = policies; self.problems = problems; self.isManaged = isManaged; self.unreadable = unreadable
    }

    public static let unreadableText = String(localized: "Your organisation's app policies could not be read, so automatic updates are paused.")

    /// Reads the forced key. Under the test tripwire the system reader reports nothing forced.
    public static func load(from managed: ManagedPreferences = ManagedPreferences()) -> AppPolicies {
        switch managed.array(preferenceKey, parse: parse(array:)) {
        case .notManaged: return .none
        case .invalid: return AppPolicies(policies: [], problems: [unreadableText], unreadable: true)
        case .value(let found): return found
        }
    }

    /// nil when the array as a whole is unusable (too many entries).
    static func parse(array: [Any]) -> AppPolicies? {
        guard array.count <= AppPolicyLimits.maxEntries else { return nil }
        var policies: [AppPolicy] = [], problems: [String] = []
        for (index, element) in array.enumerated() {
            let (policy, problem) = entry(element)
            if let policy { policies.append(policy) }
            if let problem { problems.append(String(localized: "Entry \(index + 1)") + ": " + problem) }
        }
        return AppPolicies(policies: policies, problems: problems)
    }

    private static let knownKeys: Set<String> = ["BundleID", "Action", "MaxVersion", "Reason"]

    private static func entry(_ element: Any) -> (AppPolicy?, String?) {
        guard CFGetTypeID(element as CFTypeRef) == CFDictionaryGetTypeID(), var d = element as? [String: Any] else {
            return (nil, String(localized: "This entry is not a dictionary."))
        }
        // A form can send an optional field left blank as empty text.
        for key in ["MaxVersion", "Reason"] where d[key] as? String == "" { d[key] = nil }
        func text(_ key: String) -> String? {
            guard let raw = d[key], CFGetTypeID(raw as CFTypeRef) == CFStringGetTypeID() else { return nil }
            return raw as? String
        }
        guard let bundleID = text("BundleID"), BundleFacts.isSafeBundleID(bundleID), bundleID.contains(".") else {
            return (nil, String(localized: "The BundleID is not a valid bundle identifier."))
        }
        let reason = text("Reason").flatMap { SelfServiceCatalogue.cleanText($0, limit: AppPolicyLimits.reasonBytes) }
        // Whatever else is wrong, the organisation meant to control this app: hold it.
        func held(_ problem: String) -> (AppPolicy?, String?) {
            (AppPolicy(bundleID: bundleID, reason: reason), String(localized: "\(bundleID) is held, because its policy is not valid.") + " " + problem)
        }
        if d.keys.contains(where: { !knownKeys.contains($0) }) {
            return held(String(localized: "Use only BundleID, Action, MaxVersion and Reason."))
        }
        if d["Reason"] != nil, reason == nil {
            return held(String(localized: "The Reason must be text of at most \(AppPolicyLimits.reasonBytes) UTF-8 bytes, on one line."))
        }
        switch text("Action") {
        case "hold"?:
            guard d["MaxVersion"] == nil else { return held(String(localized: "MaxVersion works only with the pin action.")) }
            return (AppPolicy(bundleID: bundleID, reason: reason), nil)
        case "pin"?:
            guard let version = text("MaxVersion").flatMap(AppPolicy.pinVersion) else {
                return held(String(localized: "The pin action needs a MaxVersion of numbers and dots, for example 15 or 15.2."))
            }
            return (AppPolicy(bundleID: bundleID, maxVersion: version, reason: reason), nil)
        default:
            return held(String(localized: "The Action must be hold or pin."))
        }
    }

    // MARK: Decisions

    private func matching(_ bundleID: String?) -> [AppPolicy] {
        guard let bundleID else { return [] }
        return policies.filter { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    /// The policy that stops this app being updated to `version`, or nil when nothing does. With several policies for
    /// one app, any that stops it is enough.
    public func hold(bundleID: String?, version: String) -> AppPolicy? {
        matching(bundleID).first { !$0.allows(version: version) }
    }

    /// The policy that stops a downloaded package, judged by the versions of the app the package itself names. The
    /// file can be newer than its listing. Without a version inside, the listing counts only when it is tied to this
    /// exact file (`listingMatchesFile`: a hash or signature); otherwise nobody knows what it holds, so it is stopped.
    func hold(bundleID: String, packageVersions: [String], listed: String, listingMatchesFile: Bool) -> AppPolicy? {
        let versions = packageVersions.isEmpty && listingMatchesFile ? [listed] : packageVersions
        return matching(bundleID).first { policy in versions.isEmpty || versions.contains { !policy.allows(version: $0) } }
    }

    /// Whether any policy names this app.
    public func names(_ bundleID: String) -> Bool { !matching(bundleID).isEmpty }

    public func hold(for outcome: AppCheckOutcome) -> AppPolicy? {
        guard case .updateAvailable(let offer) = outcome.result else { return nil }
        return hold(bundleID: outcome.app.bundleID, version: offer.displayVersion)
    }

    /// A first install (Self Service) is not an update, so a hold does not stop it, but a pin does: it says which
    /// versions the organisation accepts.
    func stopsFirstInstall(bundleID: String?, version: String) -> AppPolicy? {
        matching(bundleID).first { $0.maxVersion != nil && !$0.allows(version: version) }
    }

    /// Plain lines for `patched status`.
    public var listing: [String] {
        guard isManaged else { return ["App policies: none set on this Mac."] }
        if unreadable { return ["App policies: \(Self.preferenceKey) could not be read. It must be an array of at most \(AppPolicyLimits.maxEntries) dictionaries. Automatic updates are paused."] }
        var lines = ["App policies: \(policies.count) in force, \(problems.count) with a problem."]
        for policy in policies {
            lines.append("  \(policy.bundleID): " + (policy.maxVersionText.map { "pinned to version \($0) at most" } ?? "held")
                         + (policy.reason.map { " (\($0))" } ?? ""))
        }
        return lines + problems.map { "  Problem: " + $0 }
    }
}

extension AppPolicy {
    /// For the command line and the installer's refusal.
    public var refusalDetail: String {
        bundleID + (maxVersionText.map { " is pinned to version \($0) at most" } ?? " is held") + (reason.map { " (\($0))" } ?? "")
    }
}
