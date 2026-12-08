import Darwin
import Foundation
import ZIPFoundation

/// An opened `.3mf` archive with a path index built from one central-directory walk.
///
/// ZIPFoundation's `archive[path]` rescans the whole central directory on every call, so a
/// crafted archive with many entries turns each lookup into a full walk. All 3MF lookups go
/// through ``entry(_:)`` instead.
///
/// Not thread-safe: the underlying `Archive` reads through one shared file handle.
final class ThreeMFArchive {
    /// Cap on central-directory entries indexed. High enough that part-heavy Bambu archives,
    /// which list `3D/Objects/*.model` before `Metadata/`, still reach plate PNGs. Bounds
    /// pathological million-entry ZIPs.
    static let maxDirectoryEntries = 50000

    let url: URL
    let archive: Archive
    /// Indexed file entries in central-directory order.
    let entries: [Entry]
    /// File entries whose path ends in `.png` (ASCII case-insensitive), in central-directory order.
    let pngEntries: [Entry]
    private let entriesByPath: [String: Entry]
    private let entriesByLowercasedPath: [String: Entry]

    init(url: URL, cancellation: ParseCancellation? = nil) throws {
        guard url.isFileURL else {
            throw CocoaError(.fileReadUnknown)
        }
        try url.path.withCString { pathPtr in
            let fd = Darwin.open(pathPtr, O_RDONLY | O_NONBLOCK)
            guard fd >= 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { Darwin.close(fd) }
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw CocoaError(.fileReadUnknown)
            }
        }

        self.url = url
        archive = try Archive(url: url, accessMode: .read)
        var ordered: [Entry] = []
        var pngList: [Entry] = []
        var byPath: [String: Entry] = [:]
        var byLowerPath: [String: Entry] = [:]
        var rawEntriesSeen = 0
        for entry in archive {
            rawEntriesSeen += 1
            if rawEntriesSeen > Self.maxDirectoryEntries {
                break
            }
            if (rawEntriesSeen & 0x3FF) == 0 {
                try cancellation?.check()
            }
            guard entry.type == .file, entry.path.utf8.count <= 1024 else { continue }
            ordered.append(entry)
            if byPath[entry.path] == nil {
                byPath[entry.path] = entry
            }
            let lower = entry.path.lowercased()
            if byLowerPath[lower] == nil {
                byLowerPath[lower] = entry
            }
            if Self.pathHasPNGSuffix(entry.path) {
                pngList.append(entry)
            }
        }
        entries = ordered
        pngEntries = pngList
        entriesByPath = byPath
        entriesByLowercasedPath = byLowerPath
    }

    func entry(_ path: String) -> Entry? {
        entriesByPath[path] ?? entriesByLowercasedPath[path.lowercased()]
    }

    @inline(__always)
    private static func pathHasPNGSuffix(_ path: String) -> Bool {
        var scratch = path
        return scratch.withUTF8 { bytes in
            let n = bytes.count
            guard n >= 4 else { return false }
            @inline(__always)
            func lower(_ byte: UInt8) -> UInt8 {
                (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
            }
            return lower(bytes[n - 4]) == 0x2E
                && lower(bytes[n - 3]) == 0x70
                && lower(bytes[n - 2]) == 0x6E
                && lower(bytes[n - 1]) == 0x67
        }
    }
}
