import Foundation

/// Port of Sparkle's `SUStandardVersionComparator`: versions are split into runs of
/// digits, separators (whitespace/punctuation) and other characters; digit runs compare
/// numerically, a trailing alphabetic run ("b1") sorts below the bare version.
public enum VersionComparator {
    private enum Kind { case number, string, period, punctuation, whitespace, dash
        var separator: Bool { self == .period || self == .punctuation || self == .whitespace }
    }
    private static func kind(_ s: String) -> Kind {
        let c = (s as NSString).character(at: 0)
        if c == 46 { return .period }; if c == 45 { return .dash }
        if (CharacterSet.decimalDigits as NSCharacterSet).characterIsMember(c) { return .number }
        if (CharacterSet.whitespacesAndNewlines as NSCharacterSet).characterIsMember(c) { return .whitespace }
        if (CharacterSet.punctuationCharacters as NSCharacterSet).characterIsMember(c) { return .punctuation }
        return .string
    }
    private static func split(_ value: String) -> [String] {
        let s = value as NSString
        guard s.length > 0 else { return [] }
        var run = s.substring(to: 1), old = kind(run), result: [String] = []
        for i in 1..<s.length {
            let character = s.substring(with: NSRange(location: i, length: 1)), next = kind(character)
            if next == .dash { break }
            if old != next || old.separator { result.append(run); run = character } else { run += character }
            old = next
        }
        result.append(run); return result
    }
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        compare(lhs, rhs, orderPrerelease: true)
    }

    /// `orderPrerelease: false` keeps the plain Sparkle answer for dash suffixes (Electron's fallback for
    /// versions that are not strict SemVer, such as "v1.2.3-beta.5", keeps treating them as equal).
    static func compare(_ lhs: String, _ rhs: String, orderPrerelease: Bool) -> ComparisonResult {
        var a = split(lhs), b = split(rhs)
        func prefix(_ parts: [String]) -> Int { parts.prefix { kind($0) == .number || kind($0) == .period }.count }
        let ac = prefix(a), bc = prefix(b)
        if ac < bc { for i in ac..<bc { a.insert(kind(b[i]) == .period ? "." : "0", at: i) } }
        if bc < ac { for i in bc..<ac { b.insert(kind(a[i]) == .period ? "." : "0", at: i) } }
        let n = min(a.count, b.count)
        for i in 0..<n {
            let ka = kind(a[i]), kb = kind(b[i])
            if ka == kb || (ka.separator && kb.separator) {
                if ka == .number {
                    let x = (a[i] as NSString).longLongValue, y = (b[i] as NSString).longLongValue
                    if x != y { return x < y ? .orderedAscending : .orderedDescending }
                } else if ka == .string {
                    let result = (a[i] as NSString).compare(b[i]); if result != .orderedSame { return result }
                }
            } else {
                if kb == .string { return .orderedDescending }
                if ka == .string { return .orderedAscending }
                return ka == .number ? .orderedDescending : .orderedAscending
            }
        }
        if a.count == b.count { return orderPrerelease ? prereleaseOrder(lhs, rhs) : .orderedSame }
        let longerA = a.count > b.count
        let stringExtra = kind((longerA ? a : b)[n]) == .string
        return longerA != stringExtra ? .orderedDescending : .orderedAscending
    }

    /// Pre-release labels in release order, with their short forms. Only these are ordered; other channel
    /// names (dev, canary, nightly, snapshot, insider) have no agreed place, so a pair that differs in label
    /// and involves one of them stays equal.
    private static let prereleaseRank: [String: Int] = ["alpha": 0, "a": 0, "beta": 1, "b": 1, "pre": 2, "preview": 2, "rc": 3]

    /// `split` stops at the first dash, so "7.7.0-preview.5" and "7.7.0-rc.1" compare equal. When two versions are
    /// equal that way and both carry a suffix after the dash, the suffixes are ordered as SemVer pre-release
    /// identifiers, but only when both start with a ranked label: alpha (a) < beta (b) < pre/preview < rc, then
    /// the rest SemVer-style. Numeric suffixes ("1.0-1" against "1.0-2", package revisions), hashes ("1.2-f3b0af8") and a
    /// suffixed version against a bare one still compare equal, as before.
    ///
    /// 1Password writes the number first ("8.12.50-23.BETA"). Two suffixes of exactly that shape with the same
    /// ranked label are ordered by the number; with different labels they stay equal.
    private static func prereleaseOrder(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard let ld = lhs.firstIndex(of: "-"), let rd = rhs.firstIndex(of: "-") else { return .orderedSame }
        let ls = lhs[lhs.index(after: ld)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let rs = rhs[rhs.index(after: rd)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        func numeric(_ s: String) -> Bool { !s.isEmpty && s.count <= 18 && s.allSatisfy { $0.isASCII && $0.isNumber } }
        func plain(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
        if ls.count == 2, rs.count == 2, numeric(ls[0]), numeric(rs[0]), ls[1].lowercased() == rs[1].lowercased(),
           prereleaseRank[ls[1].lowercased()] != nil, let a = UInt64(ls[0]), let b = UInt64(rs[0]) {
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        }
        guard let l0 = ls.first, let r0 = rs.first, ls.allSatisfy(plain), rs.allSatisfy(plain),
              let lr = prereleaseRank[l0.lowercased()], let rr = prereleaseRank[r0.lowercased()] else { return .orderedSame }
        if lr != rr { return lr < rr ? .orderedAscending : .orderedDescending }
        for (x, y) in zip(ls.dropFirst(), rs.dropFirst()) {
            switch (numeric(x), numeric(y)) {
            case (true, true):
                let a = UInt64(x)!, b = UInt64(y)!
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
            case (true, false): return .orderedAscending
            case (false, true): return .orderedDescending
            case (false, false):
                let a = x.lowercased(), b = y.lowercased()
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
            }
        }
        if ls.count == rs.count { return .orderedSame }
        return ls.count < rs.count ? .orderedAscending : .orderedDescending
    }

    public static func isNewer(_ candidate: String, than installed: String) -> Bool {
        compare(candidate, installed) == .orderedDescending
    }

    /// Strips a cosmetic "v", "Version " or "Build " prefix ("Build 4215" -> "4215") before comparing
    /// display versions that come from different publishers. Sparkle build numbers are compared as-is.
    public static func stripDecoration(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "^(?:version|build|ver\\.?|v)\\s*(?=[0-9])", options: [.regularExpression, .caseInsensitive]) else {
            return trimmed
        }
        return String(trimmed[range.upperBound...])
    }
}

/// Strict SemVer 2 precedence for Electron, with Sparkle compatibility for other publisher versions.
enum ElectronVersionComparator {
    private struct Version {
        let core: [String]
        let prerelease: [String]
        init?(_ value: String) {
            let pattern = "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*))?(?:\\+([0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*))?$"
            guard let match = value.range(of: pattern, options: .regularExpression),
                  match == value.startIndex..<value.endIndex else { return nil }
            let precedence = value.split(separator: "+", maxSplits: 1)[0]
            let pieces = precedence.split(separator: "-", maxSplits: 1)
            core = pieces[0].split(separator: ".").map(String.init)
            prerelease = pieces.count == 2 ? pieces[1].split(separator: ".").map(String.init) : []
            guard prerelease.allSatisfy({ !$0.allSatisfy(\.isNumber) || $0.count == 1 || !$0.hasPrefix("0") }) else { return nil }
        }
    }
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard let a = Version(lhs), let b = Version(rhs) else { return VersionComparator.compare(lhs, rhs, orderPrerelease: false) }
        func numeric(_ x: String, _ y: String) -> ComparisonResult {
            if x.count != y.count { return x.count < y.count ? .orderedAscending : .orderedDescending }
            return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
        }
        for (x, y) in zip(a.core, b.core) { let c = numeric(x, y); if c != .orderedSame { return c } }
        if a.prerelease.isEmpty || b.prerelease.isEmpty {
            if a.prerelease.isEmpty == b.prerelease.isEmpty { return .orderedSame }
            return a.prerelease.isEmpty ? .orderedDescending : .orderedAscending
        }
        for (x, y) in zip(a.prerelease, b.prerelease) {
            let xn = x.allSatisfy(\.isNumber), yn = y.allSatisfy(\.isNumber)
            let c: ComparisonResult
            if xn && yn { c = numeric(x, y) }
            else if xn != yn { c = xn ? .orderedAscending : .orderedDescending }
            else { c = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending) }
            if c != .orderedSame { return c }
        }
        return a.prerelease.count == b.prerelease.count ? .orderedSame : (a.prerelease.count < b.prerelease.count ? .orderedAscending : .orderedDescending)
    }
}

/// The one place that decides how versions compare for each update source. Phase 1 (is an update
/// available?) and the installer (does the download match the offer, and is it strictly newer?) both use it,
/// so they can never disagree: Electron uses SemVer precedence (prereleases sort below the release),
/// Sparkle and Homebrew use Sparkle's comparator on display versions with cosmetic prefixes stripped.
public enum SourceVersioning {
    public static func compareDisplay(_ lhs: String, _ rhs: String, source: UpdateSource) -> ComparisonResult {
        if case .electron = source { return ElectronVersionComparator.compare(lhs, rhs) }
        return VersionComparator.compare(VersionComparator.stripDecoration(lhs), VersionComparator.stripDecoration(rhs))
    }

    /// Some apps (Opera and other Chromium builds) put only major.minor in CFBundleShortVersionString and the
    /// full version in CFBundleVersion: short "139.0", build "139.0.6053.38", while the Homebrew cask publishes
    /// "139.0.6053.38". For Homebrew casks only, judged against the offered version, a bundle's build stands in
    /// for its short version when offer, short and build are all-numeric dotted, the short is a component
    /// prefix of both, and either the build equals the offer, or the offer has at least two more components
    /// than the short and the build has at least as many as the offer. Installed and downloaded bundles go
    /// through the same rule, so detection, matching and the downgrade guard agree. Everything else (App Store,
    /// Electron, Sparkle, build counters, offers one component longer than the short) keeps the short version.
    ///
    /// Microsoft style (OneDrive): short "26.198.1011", build "26198.1011.0006", cask "26.198.1011.0006". The
    /// build is not an extension of the short, but it is the offer written with different dots. When short,
    /// build and offer are all-numeric dotted, the short is a component prefix of the offer, and the build and
    /// the offer have the same digits once the dots are removed (leading zeroes kept), the bundle is that
    /// offered version. This applies only where the build does not already extend the short, so the rules
    /// above are untouched.
    ///
    /// CCleaner style: short "2.11", build "194", cask "2.11.194". When the build is a single number of at least
    /// 3 digits and the offer is exactly the short with that number appended (leading zeroes ignored), the bundle
    /// is the offered version. Any other build keeps the short, so build counters ("2.0" build 4512 against cask
    /// "2.0.1") are still offered updates, unless the cask's last component happens to equal the counter. The
    /// installer refuses a staged build lower than an installed bare build counter on the same short.
    ///
    /// Appex Indexer style: short "1.0", build "8", cask "108". See `isUndotted`. Only the exact version is recognised: how
    /// much of "109" is the build can't be known, so any other offer keeps the short.
    ///
    /// LM Studio and RStudio style: short "0.4.32+3", cask "0.4.32,3". What follows a plus sign is a build label that
    /// has no part in the order (as in SemVer), so against an all-numeric offer the version is what comes before it.
    public static func bundleVersion(short: String?, build: String?, against offered: String, source: UpdateSource) -> String? {
        guard case .homebrewCask = source, let short, let build else { return short }
        // Zoom style: short "7.2.5 (90525)", build "7.2.5.90525", cask "7.2.5.90525". The short carries the build
        // number in brackets; when the build is exactly the short's version with that number appended, the build is
        // the comparable version. Any other bracketed short keeps the short.
        if let joined = bracketedBuild(short), let j = numericParts(joined), let b = numericParts(build), j == b {
            return build
        }
        if isUndotted(offered, short: short, build: build) { return offered }
        if numericParts(offered) != nil, case let plain = withoutBuildLabel(short), plain != short { return plain }
        guard let s = numericParts(short), let b = numericParts(build), let o = numericParts(offered) else { return short }
        // Microsoft Office style: short "16.115.1" or "16.115", build "16.115.26111533", cask "16.115.26110837".
        // Build and offer have the same shape, differ at most in a date-like last component of 8+ digits, and
        // the short agrees with the build's leading components: the build is the comparable version.
        if b.count >= 3, b.count == o.count, Array(b.dropLast()) == Array(o.dropLast()),
           let bl = b.last, let ol = o.last, bl.count >= 8, ol.count >= 8,
           Array(s.prefix(b.count - 1)) == Array(b.prefix(min(s.count, b.count - 1))) {
            return build
        }
        guard b.count > s.count, Array(b.prefix(s.count)) == s, o.count >= s.count, Array(o.prefix(s.count)) == s else {
            // CCleaner style: short "2.11", build "194", cask "2.11.194". The cask is the short with the build appended,
            // so the bundle is the offered version. Only on an exact match: a build that differs could be a counter
            // ("2.0" build 4512, cask "2.0.1"), and builds under 3 digits are often placeholders ("1", "0").
            if b.count == 1, b[0].count >= 3, o.count == s.count + 1, Array(o.prefix(s.count)) == s, o.last == b[0] {
                return offered
            }
            if o.count > s.count, Array(o.prefix(s.count)) == s, !(b.count > s.count && Array(b.prefix(s.count)) == s),
               let offerDigits = dottedDigits(offered), let buildDigits = dottedDigits(build), offerDigits == buildDigits {
                return offered
            }
            return short
        }
        if b == o { return build }
        guard o.count >= s.count + 2, b.count >= o.count else { return short }
        return build
    }

    /// "0.4.32+3" -> "0.4.32", when what comes before the plus sign is an all-numeric dotted version. Unchanged otherwise.
    public static func withoutBuildLabel(_ version: String) -> String {
        guard let plus = version.firstIndex(of: "+"), numericParts(String(version[..<plus])) != nil else { return version }
        return String(version[..<plus])
    }

    /// True when `offered` is a whole number of at least 3 digits that is the dotted `short` without its dots,
    /// followed by the whole-number `build` ("1.0" build "8" as "108").
    public static func isUndotted(_ offered: String, short: String?, build: String?) -> Bool {
        guard offered.count >= 3, offered.allSatisfy({ $0.isASCII && $0.isNumber }),
              let short, short.contains("."), let digits = dottedDigits(short),
              let build, !build.isEmpty, build.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return digits + build == offered
    }

    /// Zoom style: short "7.2.5 (90525)" with build "7.2.5.90525" -> that build, the whole version without brackets.
    /// Any other short, or a build that doesn't match what is in the brackets, is returned unchanged.
    public static func withoutBracketedBuild(_ short: String, build: String?) -> String {
        guard let build, let joined = bracketedBuild(short), let j = numericParts(joined), j == numericParts(build) else { return short }
        return build
    }

    /// "7.2.5 (90525)" -> "7.2.5.90525": an all-numeric dotted version followed by a bracketed number. nil otherwise.
    private static func bracketedBuild(_ short: String) -> String? {
        let trimmed = short.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") else { return nil }
        let base = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        let number = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]
        guard !base.isEmpty, !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }),
              numericParts(base) != nil else { return nil }
        return base + "." + number
    }

    /// The digits of an all-numeric dotted version with the dots removed, leading zeroes kept. nil otherwise.
    private static func dottedDigits(_ version: String) -> String? {
        let stripped = VersionComparator.stripDecoration(version)
        let parts = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        return parts.joined()
    }

    /// Canonical all-numeric dotted version: the same decoration stripping the display comparator uses
    /// ("v139.0" -> "139.0"), then leading zeroes removed from each component ("139.00" -> "139.0"), any length.
    /// nil for anything else, so every prefix and equality check agrees with display comparison.
    static func numericParts(_ version: String) -> [Substring]? {
        let stripped = VersionComparator.stripDecoration(version)
        var out: [Substring] = []
        for part in stripped.split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            let trimmed = part.drop(while: { $0 == "0" })
            out.append(trimmed.isEmpty ? Substring("0") : trimmed)
        }
        return out
    }

    /// Exact ordering of canonical numeric versions: digit strings by length then lexicographically, missing
    /// trailing components count as zero. No integer conversion, so nothing saturates. nil if either is not
    /// a canonical all-numeric dotted version.
    public static func numericCompare(_ a: String, _ b: String) -> ComparisonResult? {
        guard let x = numericParts(a), let y = numericParts(b) else { return nil }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : "0", r = i < y.count ? y[i] : "0"
            if l.count != r.count { return l.count < r.count ? .orderedAscending : .orderedDescending }
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Is the candidate strictly newer than the installed version? Sparkle compares build numbers when both
    /// sides have them; everything else compares display versions (see `bundleVersion` for Homebrew casks).
    /// `offered` is the version the feed advertised; Phase 1 passes nothing because the candidate is the offer.
    public static func isNewer(candidateShort: String, candidateBuild: String?, installedShort: String?,
                               installedBuild: String?, source: UpdateSource, offered: String? = nil) -> Result<Bool, RefusalReason> {
        if case .sparkle = source, let latestBuild = candidateBuild, let installedBuild {
            return .success(VersionComparator.isNewer(latestBuild, than: installedBuild))
        }
        let isSparkle: Bool
        if case .sparkle = source { isSparkle = true } else { isSparkle = false }
        let reference = offered ?? candidateShort
        guard let installed = bundleVersion(short: installedShort, build: installedBuild, against: reference, source: source)
                ?? (isSparkle ? installedBuild : nil) else {
            return .failure(.missingInstalledVersion)
        }
        let candidate = offered == nil ? candidateShort
            : (bundleVersion(short: candidateShort, build: candidateBuild, against: reference, source: source) ?? candidateShort)
        return .success(compareDisplay(candidate, installed, source: source) == .orderedDescending)
    }

    /// True when `version` is all-numeric dotted and strictly extends all-numeric dotted `base`.
    public static func fullOrRefined(_ version: String, of base: String) -> Bool {
        guard let v = numericParts(version), let b = numericParts(base) else { return false }
        return v.count > b.count && Array(v.prefix(b.count)) == b
    }

    /// True when both are all-numeric dotted versions with the same numeric components ("139.00" == "139.0").
    public static func sameNumeric(_ a: String, _ b: String) -> Bool {
        guard let x = numericParts(a), let y = numericParts(b) else { return false }
        return x == y
    }

    /// Does a downloaded bundle's version equal what the offer promised?
    public static func matchesOffer(_ offer: UpdateOffer, short: String?, build: String?) -> Bool {
        let version = bundleVersion(short: short, build: build, against: offer.displayVersion, source: offer.source)
        let promoted = version != nil && version != short
        let shortMatches = promoted
            ? numericCompare(version!, offer.displayVersion) == .orderedSame
            : (version.map { compareDisplay($0, offer.displayVersion, source: offer.source) == .orderedSame } ?? false)
        let buildIsDisplay = offer.buildVersion != nil && offer.buildVersion == offer.displayVersion
        let buildMatchesDisplay = buildIsDisplay && (build.map { compareDisplay($0, offer.displayVersion, source: offer.source) == .orderedSame } ?? false)
        // A promoted build must match the offer exactly; the looser display fallback never overrides that.
        guard promoted ? shortMatches : (shortMatches || buildMatchesDisplay) else { return false }
        // Homebrew split versions ("2.0,2.0.10" -> display 2.0, build 2.0.10): when the cask's build and the
        // bundle's build are both full versions extending the display version, they must be equal.
        if case .homebrewCask = offer.source, let offered = offer.buildVersion,
           fullOrRefined(offered, of: offer.displayVersion), let build, fullOrRefined(build, of: offer.displayVersion),
           numericCompare(build, offered) != .orderedSame {
            return false
        }
        if case .sparkle = offer.source, let offered = offer.buildVersion {
            guard let build, VersionComparator.compare(build, offered) == .orderedSame else { return false }
        }
        return true
    }
}

/// Some bundles (Bose Updater) carry no CFBundleShortVersionString or CFBundleVersion, only a legacy
/// CFBundleGetInfoString such as "7.1.13.5404+f3b0af8, © Bose Corporation 2026". Used only when both keys are
/// missing: the leading all-numeric dotted version with at least two components, or nil.
public enum InfoPlistVersion {
    public static func fromGetInfoString(_ text: String?) -> String? {
        guard let text else { return nil }
        let head = text.trimmingCharacters(in: .whitespaces).prefix(while: { ($0.isASCII && $0.isNumber) || $0 == "." })
        let parts = head.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.count <= 8, parts.allSatisfy({ !$0.isEmpty && $0.count <= 12 }) else { return nil }
        return String(head)
    }
}
