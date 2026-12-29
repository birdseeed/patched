// Licensed under GPL-3.0-only. See LICENSE.
//
// Counts the apps Patched can update from public sources, using Patched's own matching code. See docs/app-coverage.md for
// what the figure means. A developer tool: it is not part of the app or the `patched` command.
//
//   swift run patched-coverage <cask.json> [--installs <cask-install/365d.json>] [--sample <n> --seed <n>] [--macos <version>]
//
// cask.json is https://formulae.brew.sh/api/cask.json. Reads files only: no network, nothing installed. Prints JSON.
import Foundation
import UpdateSources

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var caskPath: String?, installsPath: String?, sampleSize = 0, seed: UInt64 = 1, macOS = HostEnvironment.current.osVersion
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    func value() -> String {
        guard !arguments.isEmpty else { fail("\(argument) needs a value") }
        return arguments.removeFirst()
    }
    switch argument {
    case "--installs": installsPath = value()
    case "--sample": sampleSize = Int(value()) ?? 0
    case "--seed": seed = UInt64(value()) ?? 1
    case "--macos": macOS = value()
    default:
        guard caskPath == nil, !argument.hasPrefix("-") else { fail("unknown argument \(argument)") }
        caskPath = argument
    }
}
guard let caskPath else { fail("usage: patched-coverage <cask.json> [--installs <file>] [--sample <n> --seed <n>] [--macos <version>]") }

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let caskData = try Data(contentsOf: URL(fileURLWithPath: caskPath))
let index = try CaskIndex(decoding: caskData)
let catalogue = try CuratedCatalogue.decode(Data(contentsOf: root.appendingPathComponent("catalogue/catalogue.json")))
let githubApps = try GitHubAppList.decode(Data(contentsOf: root.appendingPathComponent("catalogue/github-apps.json")))
guard let casks = try JSONSerialization.jsonObject(with: caskData) as? [[String: Any]] else { fail("\(caskPath) is not a list of casks") }
let environment = HostEnvironment(arch: .arm64, osVersion: macOS)

var installs: [String: Int] = [:]
if let installsPath, let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: installsPath))) as? [String: Any] {
    for item in json["items"] as? [[String: Any]] ?? [] {
        guard let cask = item["cask"] as? String, let count = item["count"] as? String else { continue }
        installs[cask] = Int(count.replacingOccurrences(of: ",", with: ""))
    }
}

func strings(_ value: Any?) -> [String] {
    if let text = value as? String { return [text] }
    if let list = value as? [Any] { return list.flatMap { strings($0) } }
    if let object = value as? [String: Any] { return strings(object["target"]) }
    return []
}
func allStrings(_ value: Any?) -> [String] {
    if let text = value as? String { return [text] }
    if let list = value as? [Any] { return list.flatMap { allStrings($0) } }
    if let object = value as? [String: Any] { return object.values.flatMap { allStrings($0) } }
    return []
}
func artifacts(_ cask: [String: Any]) -> [[String: Any]] { cask["artifacts"] as? [[String: Any]] ?? [] }
func appNames(_ cask: [String: Any]) -> [String] { artifacts(cask).flatMap { strings($0["app"]) }.map { ($0 as NSString).lastPathComponent } }

/// Every text in the cask's uninstall and zap steps, and the preference file names in them without ".plist": the only
/// places a cask names bundle IDs. `CaskIndex` decides which of them count.
func possibleBundleIDs(_ cask: [String: Any]) -> Set<String> {
    let texts = artifacts(cask).flatMap { allStrings($0["uninstall"]) + allStrings($0["zap"]) }
    return Set(texts + texts.filter { $0.hasSuffix(".plist") }.map { String(($0 as NSString).lastPathComponent.dropLast(6)) })
}

/// The offer Patched would make for the cask on this Mac, when it is one Patched can install.
func offer(_ cask: [String: Any], token: String) -> Result<UpdateOffer, RefusalReason> {
    guard let data = try? JSONSerialization.data(withJSONObject: cask) else { return .failure(.malformedFeed("cask JSON")) }
    return HomebrewResolver.parse(data, token: token, environment: environment)
}

struct Row { let token: String, app: String, installs: Int, url: String, version: String }
var funnel: [String: Int] = [:]
@MainActor func note(_ step: String) { funnel[step, default: 0] += 1 }

let pinnedTokens = Set(catalogue.feeds.values.compactMap { source -> String? in
    if case .homebrewCask(let token) = source { return token }
    return nil
})
var counted: [Row] = [], unconfirmed: [Row] = [], packages: [Row] = []
var byToken: [String: [String: Any]] = [:]

for cask in casks {
    guard let token = cask["token"] as? String else { continue }
    byToken[token] = cask
    note("casks")
    if cask["deprecated"] as? Bool == true || cask["disabled"] as? Bool == true { note("withdrawn"); continue }
    // A name with an @ in it (the beta of Firefox, say) is another edition of an app that is already counted once.
    if token.contains("@") { note("other edition"); continue }
    let names = appNames(cask)
    let hasPackage = artifacts(cask).contains { $0["pkg"] != nil }
    if names.isEmpty, !hasPackage { note("not an app (font, command-line tool, plug-in)"); continue }
    let resolved: UpdateOffer
    switch offer(cask, token: token) {
    case .failure(let reason): note("refused: \(reason.code)"); continue
    case .success(let value): resolved = value
    }
    // `UpdateInstaller.inspect` takes disk images, zips and packages. A download with no format in its address is only
    // decided from its contents, so it is left out of the count.
    switch resolved.format {
    case .dmg, .zip, .pkg: break
    case .tarball: note("format Patched can't install"); continue
    case .unknown: note("format not known before download"); continue
    }
    let row = Row(token: token, app: names.first ?? "", installs: installs[token] ?? 0, url: resolved.downloadURL.absoluteString,
                  version: resolved.displayVersion)
    if pinnedTokens.contains(token) { note("counted"); counted.append(row); continue }
    if names.isEmpty { note("installer package only, not matched to an app"); packages.append(row); continue }
    let ids = possibleBundleIDs(cask)
    let confirmed = names.contains { name in
        ids.contains { id in index.match(forAppNamed: name, bundleID: id).map { $0.token == token && !$0.lowConfidence } ?? false }
    }
    if confirmed { note("counted"); counted.append(row) } else { note("match not certain"); unconfirmed.append(row) }
}

// Entries in Patched's own lists that Homebrew's list does not already account for.
let countedTokens = Set(counted.map(\.token))
let countedIDs = Set(countedTokens.flatMap { byToken[$0].map(possibleBundleIDs) ?? [] })
let ownList = (Array(catalogue.feeds) + Array(githubApps.sources)).filter { id, source in
    if case .homebrewCask = source { return false }
    return !countedIDs.contains(id)
}.map(\.key).sorted()

struct SeededGenerator: RandomNumberGenerator {   // SplitMix64: the same seed always picks the same sample.
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
var generator = SeededGenerator(state: seed)
let sample = counted.sorted { $0.token < $1.token }.shuffled(using: &generator).prefix(max(0, sampleSize))

func json(_ row: Row) -> [String: Any] {
    ["token": row.token, "app": row.app, "installs": row.installs, "url": row.url, "version": row.version]
}
func ranked(_ rows: [Row]) -> [[String: Any]] {
    rows.sorted { ($1.installs, $0.token) < ($0.installs, $1.token) }.prefix(150).map(json)
}
let report: [String: Any] = [
    "macOS": macOS, "catalogueSerial": catalogue.serial, "githubAppsSerial": githubApps.serial,
    "homebrew": counted.count, "ownLists": ownList, "total": counted.count + ownList.count,
    "funnel": funnel, "sample": sample.map(json),
    "topUncertain": ranked(unconfirmed), "topPackages": ranked(packages),
    "countedTokens": countedTokens.sorted()
]
let output = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
print(String(decoding: output, as: UTF8.self))
