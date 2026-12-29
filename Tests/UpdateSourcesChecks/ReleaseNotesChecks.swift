import Foundation
@_spi(Testing) import UpdateSources

/// Release notes: reading HTML, Markdown and plain text safely, where each source keeps them, and fetching them.
func registerReleaseNotesChecks() {
    typealias Block = ReleaseNotesDocument.Block
    func h(_ text: String) -> Block { Block(kind: .heading, text: text) }
    func p(_ text: String) -> Block { Block(kind: .paragraph, text: text) }
    func b(_ text: String, _ level: Int = 0) -> Block { Block(kind: .bullet(level: level), text: text) }
    func html(_ text: String) -> [Block] { ReleaseNotesDocument(text, format: .html).blocks }
    func markdown(_ text: String) -> [Block] { ReleaseNotesDocument(text, format: .markdown).blocks }

    check("notes: HTML becomes headings, bullets and paragraphs") {
        try expectEqual(html("<h2>What&#8217;s new in <b>2.0</b></h2>\n<ul>\n <li>Faster\n   start</li><li><p>Fixes</p><ul><li>One &amp; two</li></ul></li></ul><p>Thanks,<br/>the team</p>after"),
                        [h("What’s new in 2.0"), b("Faster start"), b("Fixes"), b("One & two", 1), p("Thanks,\nthe team"), p("after")])
        try expectEqual(html("<pre>a\n  b</pre><p>c</p>"), [Block(kind: .code, text: "a\n  b"), p("c")])
        try expectEqual(html("<p>1.6.8<time>2026-09-24</time><span><a href=x>GitHub</a></span>, (<a>#12</a>) two <a>link</a>s</p>"), [p("1.6.8 2026-09-24 GitHub, (#12) two links")])
        try expectEqual(html("New:\n- one\n- two &lt;3"), [p("New:"), b("one"), b("two <3")], "plain text in an HTML field")
    }
    check("notes: scripts, styles, page furniture and attributes never reach the text") {
        try expectEqual(html("<html><head><title>T</title><style>p{}</style></head><body><nav>Home</nav><SCRIPT>alert('</p>')</SCRIPT><p onclick=\"a>b\">Hi <a href='https://evil.test/?x=>'>there</a><img src=x onerror=alert(1)></p><!-- <p>no</p> --></body></html>"),
                        [p("Hi there")])
        try expectEqual(html("<p>Before</p><main class=x><p>Notes</p></main><p>After</p>"), [p("Notes")])
        try expectEqual(html("<p>One</p><script>never closed <p>two</p>"), [p("One")])
        try expectEqual(html("<p>One</p><a href=\"never closed"), [p("One")])
        // An entity is text, never a tag.
        try expectEqual(html("<p>&lt;script&gt;x&lt;/script&gt; &bogus; &#0; &#xD800; &</p>"), [p("<script>x</script> &bogus;  &#xD800; &")])
    }
    check("notes: characters that hide or reorder text are removed") {
        try expectEqual(html("<p>a\u{202E}b\u{200B}c&#x202E;d\u{2066}e\u{7}f\u{E0041}</p>"), [p("abcdef")])
        try expectEqual(ReleaseNotesDocument("a\u{202E}b\u{FEFF}", format: .plain).blocks, [p("ab")])
    }
    check("notes: Markdown becomes the same blocks") {
        try expectEqual(markdown("## What's Changed ##\n* Fix [the thing](https://a.test/x_(y)) by @someone in https://a.test/1\n  * nested **bold** and `a_*b`\n1. first\n- [x] done\n\nSome *text*\nsecond line\n\nTitle\n=====\n---\n```swift\nlet a = \"*\"\n  b\n```\nend"),
                        [h("What's Changed"), b("Fix the thing by @someone in https://a.test/1"), b("nested bold and a_*b", 1), b("first"), b("done"),
                         p("Some text\nsecond line"), h("Title"), Block(kind: .code, text: "let a = \"*\"\n  b"), p("end")])
        try expectEqual(markdown("![shot](https://a.test/i.png) [![badge](b.svg)](https://a.test) text"), [p("text")])
        try expectEqual(markdown("<!-- Release notes\ngenerated --><details><summary>More</summary>\n\nfile_name_here, 2 * 3, \\*star\\*, ~5 MB, <https://a.test/b>"),
                        [p("More"), p("file_name_here, 2 * 3, *star*, ~5 MB, https://a.test/b")])
        try expectEqual(markdown("> quoted\n\n| A | B |\n|---|---|\n| 1 | 2 |"), [p("quoted"), p("A   B\n1   2")], "table")
        try expectEqual(markdown("[unclosed](https://a.test and [plain] ]"), [p("[unclosed](https://a.test and [plain] ]")])
    }
    check("notes: plain text keeps its lines and lists") {
        try expectEqual(ReleaseNotesDocument("Hello,\r\nthis is *new*.\r\n\r\n• One\r\n- Two", format: .plain).blocks,
                        [p("Hello,\nthis is *new*."), b("One"), b("Two")])
    }
    check("notes: hostile lengths are cut short and read quickly") {
        let long = ReleaseNotesDocument(String(repeating: "word ", count: 50_000), format: .plain)
        try expect(long.shortened && long.blocks.count == 1 && long.blocks[0].text.unicodeScalars.count <= ReleaseNotesDocument.maxCharacters + 1, "long text")
        let many = ReleaseNotesDocument(String(repeating: "<li>x</li>", count: 5_000), format: .html)
        try expect(many.shortened && many.blocks.count == ReleaseNotesDocument.maxBlocks, "many blocks: \(many.blocks.count)")
        // Zero-width joiners and accents count too.
        let stacked = ReleaseNotesDocument("a" + String(repeating: "\u{301}", count: 100_000), format: .plain)
        try expect(stacked.shortened && stacked.blocks[0].text.unicodeScalars.count <= ReleaseNotesDocument.maxCharacters + 1, "stacked accents")
        // Each of these would take minutes if reading it were quadratic.
        let clock = Date()
        for piece in ["<", "<a ", "<a b=\"", "<!--", "<ul>", "<svg>", "&", "&#", "[", "](", "![", "[a](", "[a](b)", "![a](b)", "`", "``` ", "` `` ", "*", "_a", "| ", "> ", "#", "- ", "\\", "\r", "</"] {
            let text = String(repeating: piece, count: ReleaseNotesDocument.maxInputBytes / piece.utf8.count)
            _ = ReleaseNotesDocument(text, format: .html); _ = ReleaseNotesDocument(text, format: .markdown); _ = ReleaseNotesDocument(text, format: .plain)
        }
        let seconds = Date().timeIntervalSince(clock)
        try expect(seconds < 120, "reading hostile notes took \(seconds) s")
    }

    func appcast(_ item: String, channel: String = "") -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:atom="http://www.w3.org/2005/Atom"><channel>\(channel)<item>\(item)
        <enclosure url="https://updates.example.test/a.zip" sparkle:version="20" sparkle:shortVersionString="2.0" length="10" type="application/octet-stream"/>
        </item></channel></rss>
        """.utf8)
    }
    func notes(_ item: String, channel: String = "") throws -> ReleaseNotes? {
        try sparkleOffer(SparkleResolver.parse(appcast(item, channel: channel), feed: feed, environment: arm)).releaseNotes
    }
    let page = URL(string: "https://updates.example.test/notes.html")!

    check("notes: a Sparkle item's description, its format and its page") {
        try expectEqual(try notes("<description><![CDATA[<p>Hi</p>]]></description><link>https://example.test/app</link>"),
                        ReleaseNotes(content: .text("<p>Hi</p>", .html), page: URL(string: "https://example.test/app")!))
        try expectEqual(try notes("<description sparkle:format=\"markdown\">**Hi**</description>")?.content, .text("**Hi**", .markdown))
        try expectEqual(try notes("<description sparkle:format=\"plain-text\">Hi &amp; bye</description>")?.content, .text("Hi & bye", .plain))
        try expectEqual(try notes("", channel: "<description>About the feed</description><link>https://example.test</link>"), nil, "the channel's own text is not notes")
        try expectEqual(try notes("<title>2.0</title><link>https://example.test/app</link>"), nil, "a link alone is not notes")
    }
    check("notes: a Sparkle notes link is resolved, https only, and picks one language") {
        try expectEqual(try notes("<sparkle:releaseNotesLink>notes.html</sparkle:releaseNotesLink>"), ReleaseNotes(content: .page(page), page: page))
        try expectEqual(try notes("<sparkle:releaseNotesLink xml:lang=\"de\">de.html</sparkle:releaseNotesLink><sparkle:releaseNotesLink xml:lang=\"en\">notes.html</sparkle:releaseNotesLink><sparkle:releaseNotesLink xml:lang=\"fr\">fr.html</sparkle:releaseNotesLink>")?.page, page)
        try expectEqual(try notes("<sparkle:fullReleaseNotesLink>notes.html</sparkle:fullReleaseNotesLink>"), ReleaseNotes(content: .page(page), page: page), "only the whole history")
        for bad in ["http://updates.example.test/notes.html", "file:///etc/passwd", "javascript:alert(1)"] {
            try expectEqual(try notes("<sparkle:releaseNotesLink>\(bad)</sparkle:releaseNotesLink>"), nil, bad)
        }
        try expectEqual(try notes("<sparkle:releaseNotesLink>notes.html</sparkle:releaseNotesLink><description>Text</description>"),
                        ReleaseNotes(content: .text("Text", .html), page: page), "text that came with the feed needs no fetch")
    }
    check("notes: nothing in the notes changes which release is offered") {
        let big = String(repeating: "x", count: 200_000)
        let offer = try sparkleOffer(SparkleResolver.parse(appcast("<description>\(big)</description><sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>"), feed: feed, environment: arm))
        try expectEqual(offer.displayVersion, "2.0"); try expectEqual(offer.minimumSystemVersion, "13.0")
        guard case .text(let kept, _)? = offer.releaseNotes?.content else { throw CheckFailure(description: "no text") }
        try expectEqual(kept.utf8.count, ReleaseNotes.maxTextBytes)
        try expectEqual(try refusal(SparkleResolver.parse(appcast("<description>\(big)</description><sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>"), feed: feed, environment: arm)), .noCompatibleItem)
    }
    check("notes: a download from a GitHub release leads to that release's notes") {
        func offer(_ url: String) -> UpdateOffer {
            UpdateOffer(displayVersion: "2", downloadURL: URL(string: url)!, format: .dmg, source: .homebrewCask(token: "x"))
        }
        try expectEqual(offer("https://github.com/a/b/releases/download/v2.0%2B1/A.dmg").releaseNotes,
                        ReleaseNotes(content: .gitHubRelease(GitHubRepository("a/b")!, tag: "v2.0%2B1"), page: URL(string: "https://github.com/a/b/releases/tag/v2.0%2B1")!))
        for other in ["https://example.test/a/b/releases/download/v2/A.dmg", "https://github.com/a/b/archive/v2.dmg", "https://github.com/a/b/releases/download/../A.dmg",
                      "https://github.com/a/b/releases/download/v2/x/A.dmg", "https://user" + "@github.com/a/b/releases/download/v2/A.dmg"] {
            try expectEqual(offer(other).releaseNotes, nil, other)
        }
    }
    check("notes: App Store notes are kept, and differing notes are not a conflict") {
        func listing(_ notes: String) -> String {
            "{\"kind\":\"mac-software\",\"bundleId\":\"com.acme.a\",\"trackId\":7,\"version\":\"3\",\"trackViewUrl\":\"https://apps.apple.com/app/id7\",\"releaseNotes\":\"\(notes)\"}"
        }
        let lookup = try AppStoreResolver.parse(Data("{\"results\":[\(listing("One")),\(listing("Two"))]}".utf8), requested: ["com.acme.a"]).get()
        try expect(lookup.conflicts.isEmpty, "conflict")
        try expect(lookup.records["com.acme.a"]?.releaseNotes?.page?.host == "apps.apple.com", "page")
    }
    check("notes: loading fetches only what is kept elsewhere") {
        let release = "https://api.github.com/repos/a/b/releases/tags/v2"
        let fetcher = FakeFetcher([page.absoluteString: .success(Data("<h1>New</h1>".utf8)), release: .success(Data("{\"body\":\"## New\"}".utf8))])
        let github = ReleaseNotes(content: .gitHubRelease(GitHubRepository("a/b")!, tag: "v2"), page: nil)
        try expectEqual(try await ReleaseNotesLoader.load(ReleaseNotes(content: .text("Hi", .plain), page: nil), fetcher: fetcher).get().blocks, [p("Hi")])
        try expectEqual(fetcher.requests, [])
        try expectEqual(try await ReleaseNotesLoader.load(ReleaseNotes(content: .page(page), page: page), fetcher: fetcher).get().blocks, [h("New")])
        try expectEqual(try await ReleaseNotesLoader.load(github, fetcher: fetcher).get().blocks, [h("New")])
        try expectEqual(fetcher.requests, [page.absoluteString, release])
        try expectEqual(fetcher.maxBytesSeen, [ReleaseNotesDocument.maxInputBytes, FetchLimits.feedBytes])
        let limited = await ReleaseNotesLoader.load(github, fetcher: FakeFetcher([release: .failure(.http(403))]))
        try expect(limited == .failure(.rateLimited("GitHub")), "limit: \(limited)")
        let insecure = await ReleaseNotesLoader.load(ReleaseNotes(content: .page(URL(string: "http://a.test")!), page: nil), fetcher: fetcher)
        try expect(insecure == .failure(.insecureFeed("http://a.test")), "http: \(insecure)")
    }
}
