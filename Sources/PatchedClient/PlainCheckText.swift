import Foundation
import UpdateSources
import UpdateInstaller

/// Localisable versions of the update checker's messages for the app's rows. In English they read the same as
/// `RefusalReason.message` and `EdSignatureBlock.message`, which the command line keeps using.
public enum PlainCheckText {
    public nonisolated static func text(_ reason: RefusalReason) -> String {
        switch reason {
        case .insecureFeed(let detail): return String(localized: "insecure feed: \(detail)")
        case .insecureRedirect(let detail): return String(localized: "refused redirect to a non-https URL: \(detail)")
        case .insecureDownload(let detail): return String(localized: "insecure download URL: \(detail)")
        case .malformedFeed(let detail): return String(localized: "malformed feed: \(detail)")
        case .tooLarge: return String(localized: "feed larger than the allowed size")
        case .noCompatibleItem: return String(localized: "no compatible release in the feed")
        case .unversioned(let detail): return String(localized: "unversioned: \(detail)")
        case .missingInstalledVersion: return String(localized: "installed app has no readable version")
        case .invalidSource(let detail): return String(localized: "invalid update source: \(detail)")
        case .network(let detail): return String(localized: "network error: \(detail)")
        case .offline(let detail): return String(localized: "couldn't reach the server: \(detail)")
        case .appStoreManaged: return String(localized: "Update in the App Store")
        case .lookupConflict(let detail): return String(localized: "conflicting App Store listings: \(detail)")
        case .rateLimited(let host): return String(localized: "\(host) is limiting checks from this network; Patched will try again later")
        }
    }

    public nonisolated static func text(_ block: EdSignatureBlock) -> String {
        switch block {
        case .keyMalformed: return String(localized: "This app's update signing key is malformed, so Patched can't verify its updates.")
        case .signatureMissing: return String(localized: "Update found, but this app only accepts updates signed by its developer, and this source isn't. Update it from the app itself.")
        case .signatureMalformed: return String(localized: "Update found, but its signature is malformed.")
        }
    }
}

/// Localisable versions of the result lines on the app's rows. In English they read the same as `OutcomeText.line`,
/// which the command line keeps using.
@_spi(Testing) public enum PlainOutcomeText {
    /// An update or a rollback. A status with no line of its own here reads as it does on the command line.
    public nonisolated static func update(name: String, _ report: AppUpdateReport) -> String {
        let from = report.fromVersion, to = report.toVersion, folder = report.backupFolder ?? "?"
        let line: String
        switch report.status {
        case "installed" where report.note != nil && report.backupFolder == nil:
            line = String(localized: "\(name): updated \(from) -> \(to); no backup kept")
        case "installed":
            line = String(localized: "\(name): updated \(from) -> \(to); backup in \(folder)")
        case "moved_from_app_store":
            line = String(localized: "\(name): moved from the App Store to the developer's version, \(from) -> \(to)")
        case "rolled_back":
            line = String(localized: "\(name): rolled back \(from) -> \(to); \(from) kept as backup in \(folder); the app's data was not rolled back")
        default:
            return OutcomeText.line(name: name, status: report.status, from: from, to: to, backupFolder: report.backupFolder,
                                    reason: report.leftovers.isEmpty ? nil : "cleanup_incomplete",
                                    detail: report.leftovers.isEmpty ? nil : "could not remove (use Recover): " + report.leftovers.joined(separator: ", "),
                                    note: report.note)
        }
        return line + (report.note.map { SummaryPunctuation.semicolon + note($0) } ?? "") + leftovers(report.leftovers)
    }

    /// Self Service: a new app, in the folder it was installed in.
    nonisolated static func installed(name: String, version: String, folder: String, leftovers paths: [String]) -> String {
        String(localized: "\(name): installed \(version) in \(folder)") + leftovers(paths)
    }

    /// How the installer says a package was installed, which it writes in English for the command line too (see the
    /// end of `AdminTransaction`'s package update). A note in any other form is shown as it is.
    private nonisolated static func note(_ text: String) -> String {
        if text == UpdateInstaller.homebrewStaleNote { return String(localized: "Homebrew still lists the old version of this app") }
        var rest = text[...]
        func take(_ prefix: String) -> Bool {
            guard rest.hasPrefix(prefix) else { return false }
            rest = rest.dropFirst(prefix.count); return true
        }
        var line: String
        if take("installed by Patched's admin helper") { line = String(localized: "installed by Patched's admin helper") }
        else if take("installed by Apple's Installer") { line = String(localized: "installed by Apple's Installer") }
        else { return text }
        if take(" from the developer's package (") {
            guard let end = rest.firstIndex(of: ")") else { return text }
            line += String(localized: " from the developer's package (\(String(rest[..<end])))")
            rest = rest[rest.index(after: end)...]
        }
        let ending = "), so it cannot be rolled back"
        if take("; no backup could be kept ("), rest.hasSuffix(ending) {
            line += String(localized: "; no backup could be kept (\(String(rest.dropLast(ending.count)))), so it cannot be rolled back")
            rest = ""
        }
        return rest.isEmpty ? line : text
    }

    private nonisolated static func leftovers(_ paths: [String]) -> String {
        paths.isEmpty ? "" : String(localized: "; warning: could not remove (use Recover): \(paths.joined(separator: ", "))")
    }
}

/// The punctuation between and after the parts of a summary such as "2 updated, 1 failed.", which Chinese writes differently.
enum SummaryPunctuation {
    nonisolated static var comma: String { String(localized: ", ") }
    nonisolated static var semicolon: String { String(localized: "; ") }
    nonisolated static var stop: String { String(localized: ".") }
    /// Between a summary and a sentence after it.
    nonisolated static var nextSentence: String { String(localized: ". ") }
}
