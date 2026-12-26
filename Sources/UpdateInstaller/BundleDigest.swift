import Foundation
import CryptoKit
import Darwin

/// SHA-256 over everything in a bundle: each item's path, kind, whether it can be run, and its contents or link
/// destination. A code signature alone would not do: nested code is checked against its developer, not its version, so a
/// bundle can hold a different (older) build of a nested tool and still verify. Owners, dates and other mode bits are
/// left out, because a backup copy does not keep them.
public enum BundleDigest {
    static let maxEntries = 1_000_000

    /// Lower-case hex. Throws on anything that is not a file, folder or link, and on anything it cannot read.
    public static func sha256Hex(ofTreeAt root: String) throws -> String {
        guard let info = FileSafety.lstatInfo(root), FileSafety.isDirectory(info) else {
            throw InstallRefusal.unsafePath("\(root) is not a folder")
        }
        var hash = SHA256(), entries = 0
        hash.update(data: Data("patched-bundle-digest-v1".utf8))
        try add(folder: root, relative: "", to: &hash, entries: &entries)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func add(folder: String, relative: String, to hash: inout SHA256, entries: inout Int) throws {
        // Throws when the folder cannot be read: an enumerator would skip it silently.
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder) }
        catch { throw InstallRefusal.io("cannot read \(folder)") }
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            entries += 1
            guard entries <= maxEntries else { throw InstallRefusal.tooLarge("\(folder) holds too many files") }
            let path = folder + "/" + name, inside = relative + "/" + name
            guard let info = FileSafety.lstatInfo(path) else { throw InstallRefusal.io("cannot read \(path)") }
            if FileSafety.isDirectory(info) {
                field("d", &hash); field(inside, &hash)
                try add(folder: path, relative: inside, to: &hash, entries: &entries)
            } else if FileSafety.isSymlink(info) {
                guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                    throw InstallRefusal.io("cannot read the link \(path)")
                }
                field("l", &hash); field(inside, &hash); field(destination, &hash)
            } else if FileSafety.isRegular(info) {
                field(info.st_mode & 0o100 != 0 ? "x" : "f", &hash); field(inside, &hash)
                hash.update(data: try contents(path))
            } else {
                throw InstallRefusal.unsafePath("\(path) is not a file, folder or link")
            }
        }
    }

    /// Length first, so no two different trees can produce the same bytes.
    private static func field(_ text: String, _ hash: inout SHA256) {
        let bytes = Data(text.utf8)
        withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
        hash.update(data: bytes)
    }

    /// The SHA-256 of one regular file, opened without following a link.
    private static func contents(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw InstallRefusal.io("cannot open \(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, FileSafety.isRegular(info) else { throw InstallRefusal.unsafePath("\(path) is not a regular file") }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 { if errno == EINTR { continue }; throw InstallRefusal.io("cannot read \(path)") }
            if count == 0 { break }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        }
        return Data(hash.finalize())
    }
}
