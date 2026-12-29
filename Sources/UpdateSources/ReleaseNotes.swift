import Foundation

// Release notes: what a developer says changed in the version on offer. They are written by strangers, so they are
// never rendered as a web page. Whatever arrives (HTML, Markdown or plain text) is reduced here to a short list of
// plain-text blocks: no scripts, images, styles, colours or links that can be clicked. Notes never decide anything:
// not whether there is an update, nor whether it installs or waits.

/// Where the notes for an update are.
public struct ReleaseNotes: Sendable, Equatable {
    public enum Format: Sendable, Equatable { case html, markdown, plain }
    public enum Content: Sendable, Equatable {
        /// The notes came with the update check.
        case text(String, Format)
        /// The notes are a page of their own, fetched only when someone asks to read them.
        case page(URL)
        /// The notes are a GitHub release's description, fetched only when someone asks to read them.
        case gitHubRelease(GitHubRepository, tag: String)
    }
    public let content: Content
    /// The https page to offer in the browser, when there is one.
    public let page: URL?

    /// The most text kept from an update check, for one app.
    public static let maxTextBytes = 64 * 1024

    public init(content: Content, page: URL?) {
        self.content = content
        self.page = page.flatMap { $0.isHTTPS ? $0 : nil }
    }

    /// Notes from text a source supplied. nil for blank text.
    static func text(_ text: String?, format: Format, page: URL?) -> ReleaseNotes? {
        guard let text else { return nil }
        let kept = String(decoding: text.utf8.prefix(maxTextBytes), as: UTF8.self)
        guard kept.contains(where: { !$0.isWhitespace }) else { return nil }
        return ReleaseNotes(content: .text(kept, format), page: page)
    }

    /// The release a file on github.com belongs to: a Homebrew or Electron update carries no notes of its own, but
    /// when its download is a GitHub release's file, that release has them.
    static func gitHubRelease(ofDownload url: URL) -> ReleaseNotes? {
        guard url.isHTTPS, url.host?.lowercased() == "github.com", url.user == nil, url.port == nil,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 7, parts[0].isEmpty, parts[3] == "releases", parts[4] == "download",
              let repository = GitHubRepository(parts[1] + "/" + parts[2]),
              parts[5].range(of: "^[A-Za-z0-9._%+@~-]{1,200}\\z", options: .regularExpression) != nil, parts[5] != ".", parts[5] != ".." else { return nil }
        return ReleaseNotes(content: .gitHubRelease(repository, tag: parts[5]),
                            page: URL(string: "https://github.com/\(repository)/releases/tag/\(parts[5])"))
    }
}

/// Release notes reduced to plain text.
public struct ReleaseNotesDocument: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case heading, paragraph, bullet(level: Int), code }
    public struct Block: Sendable, Equatable {
        public let kind: Kind
        public let text: String
        public init(kind: Kind, text: String) { self.kind = kind; self.text = text }
    }
    public internal(set) var blocks: [Block] = []
    /// The notes were longer than Patched shows.
    public internal(set) var shortened = false

    public static let maxCharacters = 20_000
    public static let maxBlocks = 400
    public static let maxInputBytes = 512 * 1024

    public init(blocks: [Block] = [], shortened: Bool = false) { self.blocks = blocks; self.shortened = shortened }

    /// Reads notes in any of the three formats. Work is proportional to the length of the text, whatever it holds.
    public init(_ text: String, format: ReleaseNotes.Format) {
        var builder = NotesBuilder()
        if text.utf8.count > Self.maxInputBytes { builder.shortened = true }
        let input = Array(String(decoding: text.utf8.prefix(Self.maxInputBytes), as: UTF8.self).unicodeScalars)
        switch format {
        case .plain: NotesLines.read(input, markdown: false, into: &builder)
        case .markdown: NotesLines.read(NotesHTML.withoutComments(input), markdown: true, into: &builder)
        case .html:
            // Some feeds put plain text where HTML belongs; its line breaks are then the only structure it has.
            if NotesHTML.hasTags(input) { NotesHTML.read(input, into: &builder) }
            else { NotesLines.read(NotesEntities.decode(input), markdown: false, into: &builder) }
        }
        blocks = builder.blocks
        shortened = builder.shortened
    }
}

/// Fetches notes that are kept somewhere else. Only a click to read them leads here.
public enum ReleaseNotesLoader {
    public static let maxPageBytes = ReleaseNotesDocument.maxInputBytes

    public static func load(_ notes: ReleaseNotes, fetcher: any HTTPFetching) async -> Result<ReleaseNotesDocument, RefusalReason> {
        do {
            switch notes.content {
            case .text(let text, let format):
                return .success(ReleaseNotesDocument(text, format: format))
            case .page(let url):
                guard url.isHTTPS else { return .failure(.insecureFeed(url.absoluteString)) }
                let text = String(decoding: try await fetcher.fetch(url, maxBytes: maxPageBytes), as: UTF8.self)
                return .success(ReleaseNotesDocument(text, format: format(of: url)))
            case .gitHubRelease(let repository, let tag):
                guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/tags/\(tag)") else {
                    return .failure(.invalidSource("GitHub release"))
                }
                let data = try await fetcher.fetch(url, maxBytes: FetchLimits.feedBytes, accept: GitHubReleaseResolver.accept,
                                                   userAgent: nil, allowedRedirectHosts: ["api.github.com"])
                guard let release = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    return .failure(.malformedFeed("GitHub release"))
                }
                return .success(ReleaseNotesDocument(release["body"] as? String ?? "", format: .markdown))
            }
        } catch FetchError.http(403) where notes.isOnGitHub, FetchError.http(429) where notes.isOnGitHub {
            return .failure(.rateLimited("GitHub"))
        } catch {
            return .failure((error as? FetchError)?.refusal ?? .network(error.localizedDescription))
        }
    }

    private static func format(of url: URL) -> ReleaseNotes.Format {
        switch url.pathExtension.lowercased() {
        case "md", "markdown": return .markdown
        case "txt": return .plain
        default: return .html
        }
    }
}

extension ReleaseNotes {
    fileprivate var isOnGitHub: Bool { if case .gitHubRelease = content { return true }; return false }
}

// MARK: Building blocks

private struct NotesBuilder {
    var blocks: [ReleaseNotesDocument.Block] = []
    var shortened = false
    private(set) var isFull = false
    private var characters = 0

    mutating func add(_ kind: ReleaseNotesDocument.Kind, _ scalars: [Unicode.Scalar]) {
        guard !isFull else { return }
        let clean = NotesText.clean(scalars, keepIndent: kind == .code)
        guard !clean.isEmpty else { return }
        let left = ReleaseNotesDocument.maxCharacters - characters
        guard blocks.count < ReleaseNotesDocument.maxBlocks, left > 0 else { isFull = true; shortened = true; return }
        // Counted in scalars, so a letter carrying thousands of accents can't get round the limit.
        if clean.count > left {
            blocks.append(.init(kind: kind, text: NotesText.string(clean.prefix(left)) + "…"))
            isFull = true; shortened = true
        } else {
            blocks.append(.init(kind: kind, text: NotesText.string(clean[...])))
        }
        characters += clean.count
    }
}

private enum NotesText {
    static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
    static func isSpace(_ s: Unicode.Scalar) -> Bool { s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}" || s == "\u{A0}" }

    /// Characters that are invisible, or that reorder the text around them so it reads as something else.
    static func isHidden(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x00...0x08, 0x0B...0x1F, 0x7F...0x9F, 0xAD, 0x61C, 0x180E, 0x200B, 0x200E, 0x200F, 0x202A...0x202E,
             0x2060...0x206F, 0xFEFF, 0xFFF9...0xFFFC, 0xE0000...0xE007F: return true
        default: return false
        }
    }

    /// Hidden characters out, spaces trimmed from both ends of every line (code keeps its indent), and at most one empty line in a row.
    static func clean(_ scalars: [Unicode.Scalar], keepIndent: Bool) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        var newlines = 0, indent: [Unicode.Scalar] = []
        for scalar in scalars {
            if scalar == "\n" || scalar.value == 0x2028 || scalar.value == 0x2029 { newlines += 1; indent = []; continue }
            if isSpace(scalar) { if scalar != "\r" { indent.append(" ") }; continue }
            if isHidden(scalar) { continue }
            if !out.isEmpty {
                if newlines > 0 { out.append(contentsOf: repeatElement("\n", count: min(newlines, 2))) }
                if newlines == 0 || keepIndent { out.append(contentsOf: indent.prefix(12)) }
            }
            newlines = 0; indent = []
            out.append(scalar)
        }
        return out
    }
}

// MARK: Entities

private enum NotesEntities {
    static let named: [String: Unicode.Scalar] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "hellip": "…",
        "bull": "•", "middot": "·", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "times": "×", "deg": "°", "euro": "€", "pound": "£", "laquo": "«", "raquo": "»",
    ]
    /// The character an entity at `index` (an "&") stands for, and where the text goes on. nil: not an entity.
    static func at(_ index: Int, in s: [Unicode.Scalar]) -> (Unicode.Scalar, next: Int)? {
        var end = index + 1
        while end < s.count, end - index <= 10, s[end] != ";" {
            guard s[end].isASCII, s[end] == "#" || s[end].properties.isAlphabetic || ("0"..."9").contains(s[end]) else { return nil }
            end += 1
        }
        guard end < s.count, s[end] == ";", end > index + 1 else { return nil }
        let name = NotesText.string(s[(index + 1)..<end])
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return (scalar, end + 1)
        }
        return named[name].map { ($0, end + 1) }
    }
    static func decode(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = [], i = 0
        out.reserveCapacity(s.count)
        while i < s.count {
            if s[i] == "&", let (scalar, next) = at(i, in: s) { out.append(scalar); i = next } else { out.append(s[i]); i += 1 }
        }
        return out
    }
}

// MARK: HTML

private enum NotesHTML {
    /// Elements whose contents are not the notes: code, media, and the furniture of a web page.
    static let skipped: Set<String> = ["script", "style", "title", "template", "noscript", "svg", "math", "iframe", "object", "canvas", "audio",
                                       "video", "select", "textarea", "button", "nav", "footer", "aside"]
    static let blockTags: Set<String> = ["p", "div", "section", "article", "main", "header", "ul", "ol", "dl", "dt", "dd", "table", "tr",
                                         "blockquote", "hr", "body", "html", "head", "details", "summary", "figure", "figcaption", "form"]

    static func isLetter(_ s: Unicode.Scalar) -> Bool { ("a"..."z").contains(s) || ("A"..."Z").contains(s) }
    static func lower(_ s: Unicode.Scalar) -> Unicode.Scalar { ("A"..."Z").contains(s) ? Unicode.Scalar(UInt8(s.value) + 32) : s }

    static func hasTags(_ s: [Unicode.Scalar]) -> Bool {
        for i in s.indices.dropLast() where s[i] == "<" && (isLetter(s[i + 1]) || s[i + 1] == "/" || s[i + 1] == "!") { return true }
        return false
    }

    /// Where `needle` (lower case) next starts, ignoring case.
    static func find(_ needle: String, in s: [Unicode.Scalar], from start: Int) -> Int? {
        let wanted = Array(needle.unicodeScalars)
        guard start >= 0, s.count >= wanted.count + start else { return nil }
        var i = start
        while i <= s.count - wanted.count {
            if lower(s[i]) == wanted[0] {
                var j = 1
                while j < wanted.count, lower(s[i + j]) == wanted[j] { j += 1 }
                if j == wanted.count { return i }
            }
            i += 1
        }
        return nil
    }

    static func withoutComments(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = [], i = 0
        out.reserveCapacity(s.count)
        while let start = find("<!--", in: s, from: i) {
            out.append(contentsOf: s[i..<start])
            guard let end = find("-->", in: s, from: start + 4) else { return out }
            i = end + 3
        }
        out.append(contentsOf: s[min(i, s.count)...])
        return out
    }

    /// The name of the tag at `index` (a "<"), whether it closes, and the index after its ">". A quoted attribute may
    /// hold a ">". nil: the tag never ends.
    static func tag(at index: Int, in s: [Unicode.Scalar]) -> (name: String, closing: Bool, next: Int)? {
        var i = index + 1
        let closing = i < s.count && s[i] == "/"
        if closing { i += 1 }
        let nameStart = i
        while i < s.count, isLetter(s[i]) || ("0"..."9").contains(s[i]) { i += 1 }
        let name = NotesText.string(s[nameStart..<i]).lowercased()
        var afterEquals = false
        while i < s.count {
            let c = s[i]
            if c == ">" { return (name, closing, i + 1) }
            if afterEquals, c == "\"" || c == "'" {
                i += 1
                while i < s.count, s[i] != c { i += 1 }
                afterEquals = false
            } else if !NotesText.isSpace(c) { afterEquals = c == "=" }
            i += 1
        }
        return nil
    }

    static func read(_ whole: [Unicode.Scalar], into builder: inout NotesBuilder) {
        var s = withoutComments(whole)
        // A page that marks its main content: leave the rest of the page out.
        if let start = find("<main", in: s, from: 0) {
            let end = find("</main", in: s, from: start) ?? s.count
            s = Array(s[start..<end])
        }
        var text: [Unicode.Scalar] = []
        var kind = ReleaseNotesDocument.Kind.paragraph
        var depth = 0, preformatted = 0, i = 0
        func flush() {
            if text.contains(where: { !NotesText.isSpace($0) }) { builder.add(kind, text); kind = .paragraph }
            text.removeAll(keepingCapacity: true)
        }
        while i < s.count, !builder.isFull {
            let c = s[i]
            if c == "<", i + 1 < s.count, isLetter(s[i + 1]) || s[i + 1] == "/" || s[i + 1] == "!" || s[i + 1] == "?" {
                guard let tag = tag(at: i, in: s) else { break }
                i = tag.next
                switch tag.name {
                case "br": text.append("\n")
                // Pages often keep a version, its date and a link apart with styling alone.
                case "a", "time":
                    if !tag.closing, let last = text.last, last.properties.isAlphabetic || last.properties.numericType != nil { text.append(" ") }
                case "td", "th": text.append(" "); text.append(" ")
                case "h1", "h2", "h3", "h4", "h5", "h6": flush(); kind = tag.closing ? .paragraph : .heading
                case "li": flush(); kind = tag.closing ? .paragraph : .bullet(level: min(max(depth - 1, 0), 3))
                case "pre":
                    flush()
                    preformatted = max(0, preformatted + (tag.closing ? -1 : 1))
                    kind = preformatted > 0 ? .code : .paragraph
                case let name where skipped.contains(name) && !tag.closing:
                    guard let end = find("</" + name, in: s, from: i) else { i = s.count; break }
                    i = end
                case let name where blockTags.contains(name):
                    flush()
                    if name == "ul" || name == "ol" { depth = max(0, depth + (tag.closing ? -1 : 1)) }
                default: break
                }
            } else if c == "&", let (scalar, next) = NotesEntities.at(i, in: s) {
                text.append(scalar); i = next
            } else {
                // Outside <pre>, a line break in the source is only a space.
                text.append(preformatted == 0 && NotesText.isSpace(c) ? " " : c); i += 1
                if preformatted == 0, text.count > 1, text[text.count - 1] == " ", text[text.count - 2] == " " { text.removeLast() }
            }
        }
        flush()
    }
}

// MARK: Markdown and plain text

private enum NotesLines {
    static func read(_ s: [Unicode.Scalar], markdown: Bool, into builder: inout NotesBuilder) {
        var pending: [Unicode.Scalar] = []
        var kind = ReleaseNotesDocument.Kind.paragraph
        var fence: Unicode.Scalar?
        func flush() {
            if !pending.isEmpty { builder.add(kind, kind == .code || !markdown ? pending : inline(pending)) }
            pending = []; kind = .paragraph
        }
        var start = 0
        while start <= s.count, !builder.isFull {
            var end = start
            while end < s.count, s[end] != "\n", s[end] != "\r" { end += 1 }
            let line = s[start..<end]
            start = end + (end + 1 < s.count && s[end] == "\r" && s[end + 1] == "\n" ? 2 : 1)

            var body = line.drop(while: NotesText.isSpace)
            let indent = line[line.startIndex..<body.startIndex].reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            while let last = body.last, NotesText.isSpace(last) { body = body.dropLast() }
            if markdown {
                let mark = body.first
                if let mark, mark == "`" || mark == "~", body.prefix(while: { $0 == mark }).count >= 3, fence == nil || fence == mark {
                    flush()
                    if fence == nil { fence = mark; kind = .code } else { fence = nil }
                    continue
                }
                if fence != nil { if !pending.isEmpty { pending.append("\n") }; pending.append(contentsOf: line); continue }
                if body.first == ">" { body = body.drop(while: { $0 == ">" || $0 == " " }) }
            }
            guard let first = body.first else { flush(); continue }
            if markdown {
                let hashes = body.prefix(while: { $0 == "#" }).count
                if (1...6).contains(hashes), body.count > hashes, body[body.startIndex + hashes] == " " {
                    flush(); kind = .heading
                    pending = Array(body.dropFirst(hashes))
                    while let last = pending.last, last == "#" || last == " " { pending.removeLast() }
                    flush(); continue
                }
                // "===" or "---" under a line makes it a heading; on its own, or as "***", it is a rule.
                let marks = body.filter { $0 != " " }
                if first == "=" || first == "-" || first == "*" || first == "_", marks.count >= 3 || first == "=", marks.allSatisfy({ $0 == first }) {
                    if first == "=" || first == "-", kind == .paragraph, !pending.isEmpty { kind = .heading }
                    flush(); continue
                }
                if first == "|" {
                    // A table: each row on its own line, without the line of dashes under the header.
                    if body.allSatisfy({ $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " }) { continue }
                    body = body.dropFirst()
                    if body.last == "|" { body = body.dropLast() }
                    body = body.map { $0 == "|" ? " " : $0 }[...]
                }
            }
            if let rest = afterMarker(body, markdown: markdown) {
                flush(); kind = .bullet(level: min(indent / 2, 3))
                pending = Array(rest)
                continue
            }
            if !pending.isEmpty {
                // An indented line goes on with the list item above it; one that isn't starts a new paragraph.
                if case .bullet = kind { if indent > 0 { pending.append(" ") } else { flush() } } else { pending.append("\n") }
            }
            pending.append(contentsOf: body)
        }
        flush()
    }

    /// The text of a list item, without its "-", "•" or "1." and any task-list box. nil: not a list item.
    private static func afterMarker(_ body: ArraySlice<Unicode.Scalar>, markdown: Bool) -> ArraySlice<Unicode.Scalar>? {
        guard let first = body.first else { return nil }
        var rest: ArraySlice<Unicode.Scalar>
        if first == "•" || first == "◦" || first == "‣" { rest = body.dropFirst() }
        else if first == "-" || first == "*" || first == "+" || first == "–" {
            rest = body.dropFirst()
            guard let next = rest.first, NotesText.isSpace(next) else { return nil }
        } else if markdown {
            let digits = body.prefix(while: { ("0"..."9").contains($0) }).count
            guard (1...3).contains(digits), body.count > digits + 1 else { return nil }
            let after = body.startIndex + digits
            guard body[after] == "." || body[after] == ")", body[after + 1] == " " else { return nil }
            rest = body.dropFirst(digits + 1)
        } else { return nil }
        rest = rest.drop(while: NotesText.isSpace)
        if markdown, rest.count >= 3, rest.first == "[", rest[rest.startIndex + 2] == "]",
           [" ", "x", "X"].contains(rest[rest.startIndex + 1]) { rest = rest.dropFirst(3) }
        return rest
    }

    /// Markdown inside a block, as plain text: a link keeps its words, an image goes, emphasis marks go.
    private static func inline(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        /// Each "[" still open: where it is in `out`, and whether it began an image.
        var brackets: [(at: Int, image: Bool)] = []
        var openTicks = Set<Int>()          // runs of this many backticks have no partner further on
        var noMoreTags = false, noMoreTargets = false
        var i = 0
        func isWord(_ index: Int) -> Bool {
            s.indices.contains(index) && (s[index].properties.isAlphabetic || s[index].properties.numericType != nil)
        }
        while i < s.count {
            let c = s[i]
            switch c {
            case "\\" where i + 1 < s.count && s[i + 1].isASCII && !isWord(i + 1) && !NotesText.isSpace(s[i + 1]):
                out.append(s[i + 1]); i += 2
            case "`":
                var run = 0
                while i + run < s.count, s[i + run] == "`" { run += 1 }
                var close: Int?
                if !openTicks.contains(run) {
                    var j = i + run
                    while j < s.count {
                        guard s[j] == "`" else { j += 1; continue }
                        var other = 0
                        while j + other < s.count, s[j + other] == "`" { other += 1 }
                        if other == run { close = j; break }
                        j += other
                    }
                    if close == nil { openTicks.insert(run) }
                }
                if let close { out.append(contentsOf: s[(i + run)..<close]); i = close + run }
                else { out.append(contentsOf: s[i..<(i + run)]); i += run }
            case "!" where i + 1 < s.count && s[i + 1] == "[":
                brackets.append((out.count, true)); out.append("["); i += 2
            case "[":
                brackets.append((out.count, false)); out.append("["); i += 1
            case "]":
                guard let open = brackets.popLast() else { out.append(c); i += 1; continue }
                var end: Int?
                if i + 1 < s.count, s[i + 1] == "(", !noMoreTargets {
                    var nesting = 0, j = i + 1
                    while j < s.count {
                        if s[j] == "(" { nesting += 1 } else if s[j] == ")" { nesting -= 1; if nesting == 0 { end = j; break } }
                        j += 1
                    }
                    if end == nil { noMoreTargets = true }
                }
                if let end {
                    // The "[" becomes a NUL, which `NotesText.clean` leaves out: taking it out here would move everything after it.
                    if open.image { out.removeSubrange(open.at...) } else { out[open.at] = "\0" }
                    i = end + 1
                } else { out.append(c); i += 1 }
            case "<" where !noMoreTags && i + 1 < s.count && (NotesHTML.isLetter(s[i + 1]) || s[i + 1] == "/"):
                guard let tag = NotesHTML.tag(at: i, in: s) else { noMoreTags = true; out.append(c); i += 1; continue }
                // <https://example.com> is an address, not a tag.
                if i + tag.name.unicodeScalars.count + 1 < s.count, s[i + tag.name.unicodeScalars.count + 1] == ":" {
                    out.append(contentsOf: s[(i + 1)..<(tag.next - 1)])
                } else if ["br", "p", "summary", "li", "tr", "div"].contains(tag.name) { out.append("\n") }
                i = tag.next
            case "&":
                if let (scalar, next) = NotesEntities.at(i, in: s) { out.append(scalar); i = next } else { out.append(c); i += 1 }
            case "*", "~", "_":
                var run = 0
                while i + run < s.count, s[i + run] == c { run += 1 }
                let before = i > 0 && !NotesText.isSpace(s[i - 1]), after = i + run < s.count && !NotesText.isSpace(s[i + run])
                // Emphasis touches a word on one side. "_" inside a word (a file name), "2 * 3" and "~5" stay.
                let emphasis = (before || after) && (c != "~" || run >= 2) && !(c == "_" && isWord(i - 1) && isWord(i + run))
                if !emphasis { out.append(contentsOf: s[i..<(i + run)]) }
                i += run
            default:
                out.append(c); i += 1
            }
        }
        return out
    }
}
