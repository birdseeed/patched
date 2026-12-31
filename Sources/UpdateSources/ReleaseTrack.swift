import Foundation

// Some developers publish several release lines of one app (Firefox and Firefox ESR, Blender and Blender LTS, 1Password and
// its beta) under one name and one bundle ID. These rules tell from the installed copy which line it follows, so that an
// update never moves it to another one unasked.

/// The line a Mozilla app was built for. Only the app's own `application.ini` says so: the release and ESR copies share
/// their name, bundle ID and Team ID, and an ESR copy's version ("153.9.0") carries no "esr".
public enum MozillaTrack: String, Sendable, Equatable {
    case release, esr, beta

    /// The apps that share a name and bundle ID between lines, and their Homebrew casks.
    static let casks = ["org.mozilla.firefox": "firefox", "org.mozilla.thunderbird": "thunderbird"]
    public static func applies(toBundleID id: String?) -> Bool { id.map { casks[$0] != nil } ?? false }

    /// Reads `RemotingName` ("firefox-esr") and the end of `SourceRepository` ("…/releases/mozilla-esr153"). Either one is
    /// enough for ESR, which is the line that must never be left by mistake. nil when neither is recognised.
    public init?(applicationINI data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            if fields[key] == nil { fields[key] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces).lowercased() }
        }
        let remoting = fields["RemotingName"] ?? ""
        let repository = fields["SourceRepository"].map { $0.split(separator: "/").last.map(String.init) ?? "" } ?? ""
        func built(_ pattern: String) -> Bool { repository.range(of: "^(?:mozilla|comm)-" + pattern + "$", options: .regularExpression) != nil }
        if remoting.hasSuffix("-esr") || built("esr[0-9]*") { self = .esr }
        else if remoting.hasSuffix("-beta") || built("beta") { self = .beta }
        else if Self.casks.values.contains(remoting) || built("release") { self = .release }
        else { return nil }
    }
}

public enum ReleaseTrack {
    /// What an update would take the installed copy away from.
    public enum Kind: String, Sendable, Equatable {
        /// A long-term support version, such as Blender 5.2.
        case longTerm
        /// A beta, nightly or other test version.
        case test
    }

    /// The test-version label in a version: "beta" in "1.6.9-beta.1", "rc" in "3.2.0-RC3", "b" in "7.5b6". nil for a
    /// normal version, including one that only ends in a letter (Zen Browser's "1.28b").
    @_spi(Testing) public static func label(in version: String?) -> String? {
        guard let version = version?.lowercased() else { return nil }
        let words = "alpha|beta|nightly|canary|preview|prerelease|pre|rc|dev|snapshot|playtest|daily|eap|insider"
        if let range = version.range(of: "(?<![a-z])(?:" + words + ")(?![a-z])", options: .regularExpression) { return String(version[range]) }
        guard let range = version.range(of: "^v?[0-9]+(?:\\.[0-9]+)+(?:a|b|fc|rc)(?=[0-9]+(?![0-9a-z]))", options: .regularExpression) else { return nil }
        return String(version[range].reversed().prefix { $0.isLetter }.reversed())
    }

    /// The copy says it is a test version: in its version or build, by a version that is only a commit ("4ec11bdae"), or
    /// by a marker of its own in Info.plist.
    @_spi(Testing) public static func isTestCopy(_ app: InstalledApp) -> Bool {
        if app.hasTestMarker || label(in: app.shortVersion) != nil || label(in: app.build) != nil { return true }
        guard let short = app.shortVersion?.lowercased(), (7...40).contains(short.count) else { return false }
        return short.allSatisfy { $0.isASCII && $0.isHexDigit } && short.contains(where: \.isLetter) && short.contains(where: \.isNumber)
    }

    /// Info.plist entries that mark a copy as a test version when its version doesn't: OmniWM's canary builds, and apps
    /// (VirtualBuddy) whose test copy has an icon named for it.
    public static func hasTestMarker(infoPlist: [String: Any]) -> Bool {
        if infoPlist["OMNIWMCanaryTag"] != nil { return true }
        return ["CFBundleIconName", "CFBundleIconFile"].contains { key in
            (infoPlist[key] as? String)?.range(of: "[ -]z?(?:Beta|Nightly|Canary)(?:\\.icns)?$", options: .regularExpression) != nil
        }
    }

    /// "5.2" for "5.2.6".
    static func series(_ version: String?) -> String? {
        guard let parts = version.flatMap(SourceVersioning.numericParts), parts.count >= 2 else { return nil }
        return parts[0] + "." + parts[1]
    }
    /// Long-term series that Homebrew's `@lts` cask no longer names once a later one replaces them. Blender supports each
    /// for two years, so two overlap.
    static let longTermSeries: [String: Set<String>] = ["blender": ["5.2"]]
}
