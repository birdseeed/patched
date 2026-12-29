import Foundation
import UpdateSources
import UpdateInstaller

/// `--install-catalogue <list.json> [<bundle ID> ...]`: installs every app in the list (or only those named) into a
/// temporary folder, with the real download, signature and notarisation checks, and deletes each one again. It uses the
/// network and gigabytes of downloads, so it runs only when asked for. Run it in the staging VM. No app is opened.
///
/// An app that comes as an installer package is downloaded and its package checked, but not installed: that needs an
/// administrator's password.
///
/// With `applications` it installs where the Catalogue screen does, /Applications or ~/Applications, and removes each app
/// again. The apps must be named, and one that is already there is refused by the installer and left alone.
func registerInstallCatalogueRealChecks(_ arguments: [String], applications: Bool = false) {
    guard let path = arguments.first, !applications || arguments.count > 1 else {
        check("install catalogue, real downloads") { throw CheckFailure(description: "usage: --install-catalogue <list.json> [<bundle ID> ...]") }
        return
    }
    let wanted = Set(arguments.dropFirst())
    do {
        let list = try InstallCatalogue.decode(Data(contentsOf: URL(fileURLWithPath: path)))
        let unknown = wanted.subtracting(list.apps.map(\.bundleID))
        check("install catalogue: every app named is in the list") { try expect(unknown.isEmpty, "not in the list: \(unknown.sorted())") }
        for app in list.apps where wanted.isEmpty || wanted.contains(app.bundleID) {
            check("install catalogue: \(app.name) (\(app.bundleID))") {
                let entry = try SelfServiceEntry(app, language: "en").unwrapChecked()
                let box = try Sandbox()
                defer { try? FileManager.default.removeItem(atPath: box.root) }
                if entry.packageApp != nil {
                    let admin = AdminUpdatePath.system(replacement: false, packages: true, helper: FakeHelper())
                    let offer: UpdateOffer
                    switch await SelfServiceResolver.resolve(entry, fetcher: URLSessionFetcher(), environment: .current) {
                    case .success(let found): offer = found
                    case .failure(let reason): throw CheckFailure(description: reason.message)
                    }
                    // Not /Applications, so an app that this Mac already has can still be checked.
                    let report = try await UpdateInstaller(locations: box.locations, adminPath: admin)
                        .installPackage(entry, offer: offer, list: SignedInstallCatalogue(data: Data(), signatureText: ""),
                                        prompt: "", root: box.root + "/Applications", dryRun: true)
                    print("     package checked: \(report.path) \(report.version)")
                    return
                }
                let root = applications ? try SelfServiceDestination.publicCatalogue() : box.root + "/home/Applications"
                try FileManager.default.createDirectory(atPath: box.root + "/home", withIntermediateDirectories: true)
                let report = try await UpdateInstaller(locations: box.locations, selfServiceRoot: root)
                    .installFromCatalogue(entry, into: root, fetcher: URLSessionFetcher())
                defer { if applications { try? FileManager.default.removeItem(atPath: report.path) } }
                try expectEqual(report.folder, root); try expectEqual(report.bundleID, app.bundleID)
                // An app that numbers itself lower than its source does would be offered the same update for ever.
                if case .success(let offer) = await SelfServiceResolver.resolve(entry, fetcher: URLSessionFetcher(), environment: .current) {
                    let facts = try BundleFacts.read(bundleAt: report.path)
                    let newer = SourceVersioning.isNewer(candidateShort: offer.displayVersion, candidateBuild: offer.buildVersion,
                                                         installedShort: facts.shortVersion, installedBuild: facts.build, source: offer.source)
                    try expect((try? newer.get()) != true, "\(offer.displayVersion) is offered again once \(report.version) is installed")
                }
                try expectEqual(CodeSigningIdentity.teamID(ofBundleAt: URL(fileURLWithPath: report.path)), app.teamID)
                guard applications else { print("     \(report.path) \(report.version)"); return }
                let again = await Result { try await UpdateInstaller(locations: box.locations, selfServiceRoot: root)
                    .installFromCatalogue(entry, into: root, fetcher: URLSessionFetcher()) }
                guard case .failure(InstallRefusal.destinationExists) = again else { throw CheckFailure(description: "a second install wasn't refused: \(again)") }
                print("     \(report.path) \(report.version)")
            }
        }
    } catch {
        check("install catalogue: the list can be read") { throw CheckFailure(description: "\(error)") }
    }
}

private extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
