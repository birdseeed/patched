// Ed25519 release signing for Patched's own updates (Apple SDK only: CryptoKit).
//
//   release-signing sign <zip> <sig-out>         private key (base64, raw 32 bytes) on stdin
//   release-signing verify <zip> <sig> <pubkey>  exit 0 only if the signature verifies
//   release-signing sign-catalogue <json> <sig-out>         private key on stdin; signs the curated catalogue
//   release-signing verify-catalogue <json> <sig> <pubkey>  exit 0 only if the catalogue signature verifies
//   release-signing sign-security-fixes <json> <sig-out>         the same, for the security fix list
//   release-signing verify-security-fixes <json> <sig> <pubkey>  the same, for the security fix list
//   release-signing sign-github-apps / verify-github-apps        the same, for the list of apps released on GitHub
//   release-signing sign-install-catalogue / verify-install-catalogue  the same, for the install catalogue
//   release-signing public-key                   private key on stdin, its public key on stdout
//   release-signing generate-test-key            a new throwaway private key on stdout (checks only)
//
// The private key is only ever read from stdin and never printed, logged or written anywhere. The .sig
// file is the 64-byte signature in base64 on one line, which is what Patched's SelfUpdater reads.
// A catalogue signature covers "patched-catalogue-v1\n" followed by the file's bytes (CuratedCatalogue.signingContext),
// so it can never pass as a release signature, nor a release signature as a catalogue one. A security fix list
// signature covers "patched-security-fixes-v1\n" (SecurityFixList.signingContext) in the same way, and a GitHub app
// list signature "patched-github-apps-v1\n" (GitHubAppList.signingContext). The install catalogue's covers
// "patched-install-catalogue-v1\n" (InstallCatalogue.signingContext).
import Foundation
import CryptoKit
import Darwin

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("release-signing: " + message + "\n").utf8))
    exit(code)
}

func readPrivateKey() -> Curve25519.Signing.PrivateKey {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard input.count <= 1024 else { fail("the key on stdin is too long") }
    let text = String(decoding: input, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { fail("no signing key on stdin") }
    guard let raw = Data(base64Encoded: text), raw.count == 32,
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
        fail("the signing key is not 32 base64-encoded bytes")
    }
    return key
}

func readArchive(_ path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.alwaysMapped]), !data.isEmpty else {
        fail("cannot read \(path)")
    }
    return data
}

let catalogueContext = Data("patched-catalogue-v1\n".utf8)
let securityFixesContext = Data("patched-security-fixes-v1\n".utf8)
let githubAppsContext = Data("patched-github-apps-v1\n".utf8)
let installCatalogueContext = Data("patched-install-catalogue-v1\n".utf8)
/// The context a command signs or verifies with: none for a release archive.
func context(_ command: String) -> Data {
    switch command {
    case "sign-catalogue", "verify-catalogue": return catalogueContext
    case "sign-security-fixes", "verify-security-fixes": return securityFixesContext
    case "sign-github-apps", "verify-github-apps": return githubAppsContext
    case "sign-install-catalogue", "verify-install-catalogue": return installCatalogueContext
    default: return Data()
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "sign"?, "sign-catalogue"?, "sign-security-fixes"?, "sign-github-apps"?, "sign-install-catalogue"?:
    let isJSON = arguments[0] != "sign"
    guard arguments.count == 3 else { fail(isJSON ? "usage: \(arguments[0]) <json> <sig-out>" : "usage: sign <zip> <sig-out>", 2) }
    let key = readPrivateKey()
    let archive = context(arguments[0]) + readArchive(arguments[1])
    guard let signature = try? key.signature(for: archive) else { fail("signing failed") }
    let line = Data((signature.base64EncodedString() + "\n").utf8)
    let fd = open(arguments[2], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { fail("cannot create \(arguments[2])") }
    let written = line.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
    guard written == line.count, fsync(fd) == 0, close(fd) == 0 else { fail("cannot write \(arguments[2])") }
case "verify"?, "verify-catalogue"?, "verify-security-fixes"?, "verify-github-apps"?, "verify-install-catalogue"?:
    guard arguments.count == 4 else { fail("usage: \(arguments[0]) <file> <sig> <public-key-base64>", 2) }
    guard let keyBytes = Data(base64Encoded: arguments[3]), keyBytes.count == 32,
          let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { fail("malformed public key") }
    guard let sigData = try? Data(contentsOf: URL(fileURLWithPath: arguments[2])), sigData.count <= 1024 else {
        fail("cannot read \(arguments[2])")
    }
    let text = String(decoding: sigData, as: UTF8.self)
    guard text.hasSuffix("\n"), !text.dropLast().contains(where: \.isWhitespace),
          let signature = Data(base64Encoded: String(text.dropLast())), signature.count == 64 else {
        fail("\(arguments[2]) is not one line holding a base64 64-byte signature")
    }
    let signed = context(arguments[0]) + readArchive(arguments[1])
    guard publicKey.isValidSignature(signature, for: signed) else {
        fail("the signature does not verify against public key \(arguments[3])")
    }
    print("release-signing: signature verifies against \(arguments[3])")
case "public-key"?:
    guard arguments.count == 1 else { fail("usage: public-key", 2) }
    print(readPrivateKey().publicKey.rawRepresentation.base64EncodedString())
case "generate-test-key"?:
    guard arguments.count == 1 else { fail("usage: generate-test-key", 2) }
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
default:
    fail("usage: release-signing sign|verify|sign-catalogue|verify-catalogue|sign-security-fixes|verify-security-fixes|sign-github-apps|verify-github-apps|sign-install-catalogue|verify-install-catalogue|public-key|generate-test-key", 2)
}
