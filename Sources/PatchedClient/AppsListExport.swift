import Foundation

/// The Applications list as CSV, for its Export CSV button. Pure: building it reads and writes nothing.
/// Every app the last check found is included, hidden apps and background helpers too, so the file can be compared
/// line by line with another updater's list. Sorted by name. Cells are quoted as the history export quotes them.
public enum AppsListCSV {
    public static let header = ["App", "Bundle ID", "Installed version", "Latest version", "Update available", "Status",
                                "Source", "Source detail", "Hidden", "Background helper", "Path", "Homebrew cask"]

    public static func text(_ rows: [AppUpdateRow]) -> String {
        let yes = String(localized: "Yes"), no = String(localized: "No")
        var lines = [header.map(HistoryCSV.cell).joined(separator: ",")]
        let sorted = rows.filter { $0.status != .pending }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for row in sorted {
            let cells = [row.name, row.bundleID ?? "", row.installedVersion, row.hasUpdateToShow || row.isSkipped ? (row.latestVersion ?? "") : "",
                         row.hasUpdateToShow ? yes : no, row.statusText, row.sourceBadge ?? "",
                         row.isAppStoreCopyCheckedElsewhere ? "" : row.outcome?.source?.locator ?? "",
                         row.isIgnored ? yes : no, row.isBackgroundOnly ? yes : no, row.path, row.homebrewToken ?? ""]
            lines.append(cells.map(HistoryCSV.cell).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// How many apps `text` writes.
    public static func count(_ rows: [AppUpdateRow]) -> Int { rows.filter { $0.status != .pending }.count }

    /// The suggested file name, dated so repeated exports don't overwrite each other.
    public static func fileName(at date: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        return String(localized: "Patched apps \(day).csv")
    }
}
