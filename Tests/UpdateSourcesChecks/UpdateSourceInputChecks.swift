import Foundation
import UpdateSources

// What someone can paste as an app's update source, and saving it in catalogue.json. Temporary folders only.

func registerUpdateSourceInputChecks() {
    check("source input: GitHub repositories, however they are written") {
        let want = UpdateSource.githubRelease(repository: GitHubRepository("jamf/jamf-printer-manager")!)
        for text in ["jamf/jamf-printer-manager", "https://github.com/jamf/jamf-printer-manager", "github.com/jamf/jamf-printer-manager",
                     "https://www.github.com/jamf/jamf-printer-manager/", "https://github.com/jamf/jamf-printer-manager.git",
                     "https://github.com/jamf/jamf-printer-manager/releases/latest", "  https://github.com/jamf/jamf-printer-manager/releases/tag/v3.0.0\n",
                     "https://github.com/jamf/jamf-printer-manager?tab=readme-ov-file#install"] {
            try expectEqual(try UpdateSourceInput.parse(text).get(), want, text)
        }
    }
    check("source input: Sparkle feeds, including one kept on GitHub") {
        for (text, feed) in [("https://example.com/appcast.xml", "https://example.com/appcast.xml"),
                             ("example.com/updates/appcast.xml", "https://example.com/updates/appcast.xml"),
                             ("https://example.com/feed?app=1", "https://example.com/feed?app=1"),
                             ("https://github.com/owner/name/releases/latest/download/appcast.xml", "https://github.com/owner/name/releases/latest/download/appcast.xml"),
                             ("https://raw.githubusercontent.com/owner/name/main/appcast.xml", "https://raw.githubusercontent.com/owner/name/main/appcast.xml")] {
            try expectEqual(try UpdateSourceInput.parse(text).get(), .sparkle(feed: URL(string: feed)!), text)
        }
    }
    check("source input: everything else is refused, with the reason") {
        for (text, problem) in [("", UpdateSourceInput.Problem.empty), ("  \n", .empty), ("http://example.com/appcast.xml", .insecure),
                                ("http://github.com/owner/name", .insecure), ("https://github.com/owner", .notARepository), ("https://github.com", .notARepository),
                                ("https://example.com", .unreadable), ("https://example.com/", .unreadable), ("https://user:pw@example.com/a.xml", .unreadable),
                                ("ftp://example.com/a.xml", .unreadable), ("file:///etc/a.xml", .unreadable), ("javascript:alert(1)", .unreadable),
                                ("two words", .unreadable), ("https://localhost/a.xml", .unreadable), ("word", .unreadable),
                                ("https://example.com/" + String(repeating: "a", count: 3000), .unreadable)] {
            guard case .failure(let got) = UpdateSourceInput.parse(text) else { throw CheckFailure(description: "accepted \(text.prefix(60))") }
            try expectEqual(got, problem, String(text.prefix(60)))
        }
    }
    check("catalogue edit: a source is added, replaced and removed, and every other entry is kept") {
        let file = try editFolder().appendingPathComponent("catalogue.json")
        try Data(mixedCatalogue.utf8).write(to: file)
        let before = try UserCatalogue.load(from: file).entries
        let feed = UpdateSource.sparkle(feed: URL(string: "https://example.test/feed.xml?a=1&b=2")!)
        let repository = UpdateSource.githubRelease(repository: GitHubRepository("owner/name")!)
        for (source, did) in [(feed, UserCatalogue.SourceEdit.added), (feed, .unchanged), (repository, .replaced)] {
            try expectEqual(try UserCatalogue.setSource(source, bundleID: "com.new.app", at: file), did)
            var expected = before; expected["com.new.app"] = .source(source)
            try expectEqual(try UserCatalogue.load(from: file).entries, expected)
        }
        try expectEqual(mode(file), 0o600, "mode")
        try expectEqual(try UserCatalogue.setSource(nil, bundleID: "com.new.app", at: file), .removed)
        try expectEqual(try UserCatalogue.setSource(nil, bundleID: "com.new.app", at: file), .unchanged)
        try expectEqual(try UserCatalogue.load(from: file).entries, before)
    }
    check("catalogue edit: a source is refused for an ignored app, and when the file could not hold it") {
        let file = try editFolder().appendingPathComponent("catalogue.json")
        try Data(mixedCatalogue.utf8).write(to: file)
        let repository = GitHubRepository("owner/name")!
        for (source, bundleID) in [(UpdateSource.githubRelease(repository: repository), "com.keep.ignored"), (.githubRelease(repository: repository), ""),
                                   (.githubRelease(repository: repository, assetPrefix: "App"), "com.new.app"), (.appStore(trackID: 1), "com.new.app")] {
            do { _ = try UserCatalogue.setSource(source, bundleID: bundleID, at: file); throw CheckFailure(description: "accepted \(source) for \(bundleID)") }
            catch is CatalogueError {}
        }
        try expectEqual(try Data(contentsOf: file), Data(mixedCatalogue.utf8), "the file changed")
        let missing = try editFolder().appendingPathComponent("Updater/catalogue.json")
        try expectEqual(try UserCatalogue.setSource(nil, bundleID: "com.new.app", at: missing), .unchanged)
        try expect(!FileManager.default.fileExists(atPath: missing.deletingLastPathComponent().path), "removing created a folder")
        try expectEqual(try UserCatalogue.setSource(.githubRelease(repository: repository), bundleID: "com.new.app", at: missing), .added)
    }
}
