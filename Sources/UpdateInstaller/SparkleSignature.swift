import Foundation
import CryptoKit

/// Sparkle EdDSA (ed25519) signature over the archive bytes.
public enum SparkleSignature {
    /// - Parameters:
    ///   - publicKey: the installed app's `SUPublicEDKey`, or nil when it has none.
    ///   - signature: the offer's `sparkle:edSignature`.
    /// If the app pins a key, the offer must carry a signature and it must verify. A malformed key is a refusal.
    public static func check(publicKey: String?, signature: String?, archivePath: String) throws {
        guard try matchesInstalledKey(publicKey: publicKey, signature: signature, archivePath: archivePath) else {
            throw InstallRefusal.edSignatureInvalid("signature does not match the download")
        }
    }

    /// As `check`, but a well-formed signature that does not match the installed key returns false instead of
    /// throwing, so the caller can try Sparkle's key-rotation rule (`checkRotatedKey`). Every other failure (a
    /// malformed key, a missing or malformed signature, an unreadable download) still throws. True when the app
    /// pins no key.
    public static func matchesInstalledKey(publicKey: String?, signature: String?, archivePath: String) throws -> Bool {
        guard let publicKey else { return true }
        let key = try parseKey(publicKey, what: "the installed app's SUPublicEDKey")
        let signatureBytes = try parseSignature(signature)
        return key.isValidSignature(signatureBytes, for: try readArchive(archivePath))
    }

    /// Sparkle's key rotation, for a download that did not match the installed key. The developer may change keys
    /// when the new app is code-signed by the same Developer ID team: the new app then carries the new key, and
    /// the download must verify against it. The caller must already have verified the staged app's code signature
    /// pinned to the installed app's Team ID and Gatekeeper; that, not the new key, is what is trusted here.
    /// Refuses when the new app has no key, the same key, or a key the download does not verify against.
    public static func checkRotatedKey(oldKey: String?, newKey: String?, signature: String?, archivePath: String) throws {
        guard let newKey, !newKey.isEmpty else {
            throw InstallRefusal.edSignatureInvalid("signature does not match the download, and the new version carries no SUPublicEDKey")
        }
        let trimmedNew = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedNew != oldKey?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw InstallRefusal.edSignatureInvalid("signature does not match the download")
        }
        let key = try parseKey(trimmedNew, what: "the new version's SUPublicEDKey")
        guard key.isValidSignature(try parseSignature(signature), for: try readArchive(archivePath)) else {
            throw InstallRefusal.edSignatureInvalid("signature matches neither the installed key nor the new version's key")
        }
    }

    private static func parseKey(_ text: String, what: String) throws -> Curve25519.Signing.PublicKey {
        guard let keyBytes = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)), keyBytes.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else {
            throw InstallRefusal.edSignatureInvalid("\(what) is malformed")
        }
        return key
    }

    private static func parseSignature(_ signature: String?) throws -> Data {
        guard let signature, !signature.isEmpty else { throw InstallRefusal.edSignatureMissing }
        guard let bytes = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)), bytes.count == 64 else {
            throw InstallRefusal.edSignatureInvalid("signature is not 64 base64-encoded bytes")
        }
        return bytes
    }

    private static func readArchive(_ path: String) throws -> Data {
        do { return try Data(contentsOf: URL(fileURLWithPath: path), options: [.alwaysMapped]) }
        catch { throw InstallRefusal.io("cannot read the download for signature checking") }
    }
}
