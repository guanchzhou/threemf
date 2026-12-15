import Darwin
import Foundation
import ZIPFoundation

public enum ThreeMFArchiveError: Error, Equatable {
    case gcodePlateNotFound(Int)
}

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

    /// Matches Bambu/Orca `Metadata/plate_%1%.gcode` plate index range.
    private static let maxGcodePlateIndex = 1024
    private static let gcodePlatePathPrefix = "metadata/plate_"
    private static let gcodePlatePathSuffix = ".gcode"
    private static let maxInitialGCodeExtractCapacity = 4 * 1024 * 1024

    let url: URL
    let archive: Archive
    /// Indexed file entries in central-directory order.
    let entries: [Entry]
    /// File entries whose path ends in `.png` (ASCII case-insensitive), in central-directory order.
    let pngEntries: [Entry]
    /// Plate indices with a canonical `Metadata/plate_<N>.gcode` entry, sorted ascending.
    let gcodePlateNumbers: [Int]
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
        var gcodePlates = Set<Int>()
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
            if let plate = Self.gcodePlateNumber(lower) {
                gcodePlates.insert(plate)
            }
        }
        entries = ordered
        pngEntries = pngList
        gcodePlateNumbers = gcodePlates.sorted()
        entriesByPath = byPath
        entriesByLowercasedPath = byLowerPath
    }

    func entry(_ path: String) -> Entry? {
        entriesByPath[path] ?? entriesByLowercasedPath[path.lowercased()]
    }

    /// Extracts and parses G-code for one Bambu/Orca sliced plate (`Metadata/plate_<N>.gcode`).
    /// Only the requested plate is decompressed into memory.
    func parsePlateToolpath(
        _ number: Int,
        limits: ResourceLimits,
        cancellation: ParseCancellation? = nil,
        outputSegmentBudget: Int,
        computesStatistics: Bool
    ) throws -> ToolpathData {
        try cancellation?.check()
        guard number >= 1,
              let entry = entry("Metadata/plate_\(number).gcode"),
              gcodePlateNumbers.contains(number)
        else {
            throw ThreeMFArchiveError.gcodePlateNotFound(number)
        }

        let data = try extractGCodeEntry(
            entry,
            limits: limits,
            cancellation: cancellation
        )
        guard !data.isEmpty else {
            throw GCodeParserError.noSegments
        }
        return try GCodeParser.parse(
            data: data,
            limits: limits,
            cancellation: cancellation,
            outputSegmentBudget: outputSegmentBudget,
            computesStatistics: computesStatistics
        )
    }

    /// Returns the plate index for a canonical `Metadata/plate_<N>.gcode` archive path.
    private static func gcodePlateNumber(_ lower: String) -> Int? {
        guard lower.hasPrefix(gcodePlatePathPrefix), lower.hasSuffix(gcodePlatePathSuffix) else {
            return nil
        }
        let mid = lower.dropFirst(gcodePlatePathPrefix.count).dropLast(gcodePlatePathSuffix.count)
        guard let n = Int(mid), n >= 1, n <= maxGcodePlateIndex, String(n) == mid else { return nil }
        return n
    }

    private func extractGCodeEntry(
        _ entry: Entry,
        limits: ResourceLimits,
        cancellation: ParseCancellation?
    ) throws -> Data {
        guard let cap = UInt64(exactly: limits.maxGCodeFileBytes), entry.uncompressedSize <= cap else {
            throw GCodeParserError.fileTooLarge
        }
        var data = Data()
        data.reserveCapacity(min(Int(entry.uncompressedSize), Self.maxInitialGCodeExtractCapacity))
        _ = try archive.extract(entry) { chunk in
            try cancellation?.check()
            if UInt64(data.count) + UInt64(chunk.count) > cap {
                throw GCodeParserError.fileTooLarge
            }
            data.append(chunk)
        }
        return data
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

public extension ThreeMFExtractor {
    /// Returns nil for an unsliced project. A missing requested plate in a sliced file is an error.
    static func slicedToolpath(
        from url: URL, plate: Int?, outputSegmentBudget: Int, computesStatistics: Bool = false
    ) throws -> ToolpathData? {
        let archive = try ThreeMFArchive(url: url)
        guard let first = archive.gcodePlateNumbers.first else { return nil }
        return try archive.parsePlateToolpath(
            plate ?? first, limits: .cli, outputSegmentBudget: outputSegmentBudget,
            computesStatistics: computesStatistics
        )
    }
}
