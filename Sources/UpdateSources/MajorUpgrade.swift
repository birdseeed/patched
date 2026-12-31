import Foundation

/// Why an available update is a major upgrade rather than an ordinary update. A major upgrade may need a new or
/// paid licence, so Patched shows it but never installs it as part of Update All, an automatic run or
/// `patched update --all`: only a click on that one app (after a confirmation) or `patched update <app>` installs it.
public enum MajorUpgrade: Sendable, Equatable {
    /// The developer's Sparkle feed says the installed version can't update to this release automatically
    /// (`sparkle:minimumAutoupdateVersion` is above the installed build). Sparkle itself asks the user first.
    case developerMarked(minimumAutoupdateVersion: String)
    /// The feed marks the release as informational (`sparkle:informationalUpdate`): the developer wants people to
    /// read about it rather than have it installed for them.
    case informational
    /// The first number of the version goes up (2.10.7 to 3.0.1, or 2025.3.8 to 2026.3.1).
    case newMajorVersion(from: String, to: String)
    /// The installed copy is a long-term or test version, and the offer is the regular one (Blender 5.2 LTS to 5.3).
    case leavesTrack(ReleaseTrack.Kind)

    /// Stable code for `patched check --json` and refusals.
    public var code: String {
        switch self {
        case .developerMarked: return "major_upgrade_developer"
        case .informational: return "major_upgrade_informational"
        case .newMajorVersion: return "major_upgrade_version"
        case .leavesTrack: return "major_upgrade_track"
        }
    }

    /// Short form for the command line.
    public var summary: String {
        switch self {
        case .developerMarked(let minimum): return "the developer marks it as a major upgrade (automatic updates need \(minimum) or later)"
        case .informational: return "the developer marks it as informational"
        case .newMajorVersion(let from, let to): return "a new major version (\(from) to \(to))"
        case .leavesTrack(.longTerm): return "the regular version, in place of the long-term version installed"
        case .leavesTrack(.test): return "the regular version, in place of the test version installed"
        }
    }
}

/// Decides whether an offer is a major upgrade. Pure: it reads only the installed versions and the offer.
///
/// A Sparkle feed that publishes `minimumAutoupdateVersion` is the developer's own answer and is final, either way.
/// Otherwise an informational release is an upgrade, and for every other source a rise in the first number of the
/// version is. Rapid-release and build-style numbering (Chrome 134 to 135, Teams 26225 to 26304) is left alone:
/// a first number of 100 or more that is not a year is not treated as a major version. An ESR cask is the exception:
/// its first number rises only when Mozilla starts a new long-term version (Firefox ESR 140 to 153).
public enum MajorUpgradeRule {
    /// First numbers in this range are read as years (RDM 2025 to 2026), which do mark major releases.
    static let years = 1990...2100

    public static func classify(installedShortVersion: String?, installedBuild: String?, offer: UpdateOffer) -> MajorUpgrade? {
        if let minimum = offer.minimumAutoupdateVersion {
            guard let installed = installedBuild ?? installedShortVersion else { return nil }
            return VersionComparator.compare(installed, minimum) == .orderedAscending
                ? .developerMarked(minimumAutoupdateVersion: minimum) : offer.leavesTrack.map(MajorUpgrade.leavesTrack)
        }
        if offer.informational { return .informational }
        let leaving = offer.leavesTrack.map(MajorUpgrade.leavesTrack)
        guard let installed = installedShortVersion, let from = leadingNumber(installed),
              let to = leadingNumber(offer.displayVersion), to > from else { return leaving }
        if to >= 100 && !years.contains(to) && !isESR(offer.source) { return leaving }
        return .newMajorVersion(from: installed, to: offer.displayVersion)
    }

    private static func isESR(_ source: UpdateSource) -> Bool {
        if case .homebrewCask(let token) = source { return token.hasSuffix("@esr") }
        return false
    }

    /// The first run of digits, when the version starts with one (an optional leading "v" is skipped).
    static func leadingNumber(_ version: String) -> Int? {
        var text = Substring(version.trimmingCharacters(in: .whitespaces))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let digits = text.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        return Int(digits)
    }
}

extension AppCheckOutcome {
    /// Set when the available update is a major upgrade. Never set for App Store apps, which Patched does not install.
    public var majorUpgrade: MajorUpgrade? {
        guard case .updateAvailable(let offer) = result, !app.isAppStore else { return nil }
        return MajorUpgradeRule.classify(installedShortVersion: app.shortVersion, installedBuild: app.build, offer: offer)
    }
}
