import Foundation
import UpdateSources

// "Report Missing App…": a click on an app that Patched finds no update source for (or only an unconfirmed one)
// gathers what the checker saw for that app and opens a pre-filled issue on the public repository, so the app can
// be added to the curated catalogue. The same text is copied to the clipboard for people who would rather email it.
// Nothing is sent by Patched itself: the person reads the issue in their browser and chooses whether to submit it.

/// The text of one missing-app report. Pure, so it can be checked without a window or a network.
public struct MissingAppReport: Equatable, Sendable {
    public let title: String
    public let body: String

    /// Lines of checker reasoning kept, and the longest line kept, so the issue URL stays well inside what GitHub
    /// and browsers accept.
    public static let maxTraceLines = 40
    public static let maxLineLength = 300
    public static let maxBodyLength = 6000

    /// The issue template in the repository that labels these reports.
    public static let templateName = "missing-app.md"

    /// The report for one app. `trace` is the `patched check --explain` reasoning for it; nil when it could not be
    /// produced (the app moved, or the catalogue is unreadable), in which case the report says so.
    /// Only the app's file name and whether it lives in the user's own Applications folder are included: never the
    /// full path, which can contain the account name.
    public static func make(name: String, path: String, bundleID: String?, version: String, status: String,
                            trace: [String]?, patchedVersion: String?, macOSVersion: String) -> MissingAppReport {
        let fileName = (path as NSString).lastPathComponent
        let folder = path.hasPrefix("/Applications/") ? "/Applications"
            : (path.contains("/Applications/") ? "~/Applications" : "another folder")
        var lines = [
            "Patched could not find an update source for this app.",
            "",
            "- App: \(clean(name))",
            "- File: \(clean(fileName)) in \(folder)",
            "- Bundle ID: \(clean(bundleID ?? "none"))",
            "- Installed version: \(clean(version))",
            "- Patched says: \(clean(status))",
            "- Patched \(clean(patchedVersion ?? "unknown")) on macOS \(clean(macOSVersion))",
            "",
            "Where does this app normally get its updates from? (its own updater, a download page, GitHub, the App Store…)",
            "",
            "",
            "<details><summary>What Patched checked</summary>",
            "",
            "```",
        ]
        if let trace, !trace.isEmpty {
            let kept = trace.prefix(maxTraceLines).map { clean(String($0.prefix(maxLineLength))).replacingOccurrences(of: "```", with: "'''") }
            lines += kept
            if trace.count > maxTraceLines { lines.append("… \(trace.count - maxTraceLines) more lines") }
        } else {
            lines.append("(not available: check the app again, then report it)")
        }
        lines += ["```", "", "</details>"]
        var body = lines.joined(separator: "\n")
        if body.count > maxBodyLength { body = String(body.prefix(maxBodyLength)) + "\n```\n(cut short)\n</details>" }
        return MissingAppReport(title: "Missing app: \(clean(name))" + (bundleID.map { " (\(clean($0)))" } ?? ""), body: body)
    }

    /// The pre-filled new-issue page on `repository`.
    public func issueURL(repository: URL) -> URL? {
        var components = URLComponents(url: repository.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "template", value: Self.templateName),
                                  URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body)]
        return components?.url
    }

    /// The same report as a plain-text email body, title first.
    public var clipboardText: String { title + "\n\n" + body }

    /// One line, no control characters.
    private static func clean(_ text: String) -> String {
        String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
    }
}
