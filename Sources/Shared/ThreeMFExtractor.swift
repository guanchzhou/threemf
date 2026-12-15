import Foundation
import ZIPFoundation

public enum ThreeMFExtractorError: Error, LocalizedError {
    case cannotOpenArchive
    case noThumbnailFound
    case thumbnailTooLarge

    public var errorDescription: String? {
        switch self {
        case .cannotOpenArchive:
            "Cannot open .3mf archive"
        case .noThumbnailFound:
            "No thumbnail image found in .3mf file"
        case .thumbnailTooLarge:
            "Thumbnail image exceeds maximum allowed size"
        }
    }
}

public enum ThreeMFExtractor {
    /// Maximum allowed thumbnail size (10 MB) to prevent ZIP bomb attacks
    private static let maxThumbnailSize = 10 * 1024 * 1024

    /// Per-plate JSON sidecar cap (256 KB).
    private static let maxPlateJSONSize = 256 * 1024

    /// Aggregate decompression byte budget across all thumbnail candidates in one call (24 MB).
    static let maxAggregateExtractBytes = 24 * 1024 * 1024

    /// Cap on *candidate* thumbnail paths considered during the extractThumbnail fallback.
    /// Only paths under `metadata/` / `thumbnail/` with a `.png` suffix count; model entries
    /// do not. Bounds extraction attempts, not directory walks.
    static let maxFallbackCandidates = 32

    private final class ExtractionBudget {
        private(set) var remaining: Int

        init(_ total: Int) {
            remaining = total
        }

        func consume(_ byteCount: Int) throws {
            guard byteCount >= 0, byteCount <= remaining else {
                remaining = 0
                throw ThreeMFExtractorError.thumbnailTooLarge
            }
            remaining -= byteCount
        }
    }

    private static let smallThumbnailPaths = [
        "Metadata/plate_1_small.png",
    ]

    private static let knownThumbnailPaths = [
        "Metadata/plate_1.png",
        "Metadata/plate_no_light_1.png",
        "Metadata/plate_1_no_light.png",
        "Metadata/top_1.png",
    ]

    public static func extractThumbnail(
        from fileURL: URL,
        cancellation: ParseCancellation? = nil,
        preferredMaxPixelSize: Int? = nil
    ) throws -> Data {
        try cancellation?.check()
        let archive: ThreeMFArchive
        do {
            archive = try ThreeMFArchive(url: fileURL)
        } catch {
            throw ThreeMFExtractorError.cannotOpenArchive
        }
        return try extractThumbnail(
            from: archive,
            cancellation: cancellation,
            preferredMaxPixelSize: preferredMaxPixelSize
        )
    }

    /// Returns the first candidate that extracts and validates as a PNG. A corrupt or oversized
    /// candidate does not end the search until the aggregate decompression budget is exhausted;
    /// cancellation aborts immediately. When `preferredMaxPixelSize <= 128`, small Finder icon
    /// renders (`plate_1_small.png`) are preferred before multi-megabyte full plate renders.
    static func extractThumbnail(
        from archive: ThreeMFArchive,
        cancellation: ParseCancellation? = nil,
        preferredMaxPixelSize: Int? = nil,
        aggregateByteBudget: Int = maxAggregateExtractBytes
    ) throws -> Data {
        var sawTooLarge = false
        var tried = Set<String>()
        let budget = ExtractionBudget(aggregateByteBudget)

        func attempt(_ entry: Entry) throws -> Data? {
            try cancellation?.check()
            do {
                return try validatedPNG(
                    extractThumbnailEntry(
                        entry,
                        from: archive,
                        budget: budget,
                        cancellation: cancellation
                    )
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch ThreeMFExtractorError.thumbnailTooLarge {
                sawTooLarge = true
            } catch {}
            return nil
        }

        let priorityPaths: [String] = if let maxPx = preferredMaxPixelSize, maxPx <= 128 {
            smallThumbnailPaths + knownThumbnailPaths
        } else {
            knownThumbnailPaths
        }

        for path in priorityPaths {
            try cancellation?.check()
            guard budget.remaining > 0 else { break }
            guard let entry = archive.entry(path) else { continue }
            tried.insert(entry.path)
            if let data = try attempt(entry) {
                return data
            }
        }

        // Retain only the best candidates, preserving central-directory order for ties.
        var candidates: [(rank: Int, entry: Entry)] = []
        for entry in archive.pngEntries {
            try cancellation?.check()
            guard !tried.contains(entry.path),
                  let rank = fallbackPriority(for: entry.path, preferredMaxPixelSize: preferredMaxPixelSize)
            else { continue }
            let index = candidates.firstIndex { $0.rank > rank } ?? candidates.count
            guard index < maxFallbackCandidates else { continue }
            candidates.insert((rank, entry), at: index)
            if candidates.count > maxFallbackCandidates { candidates.removeLast() }
        }
        for (_, entry) in candidates {
            try cancellation?.check()
            guard budget.remaining > 0 else { break }
            if let data = try attempt(entry) {
                return data
            }
        }

        throw sawTooLarge ? ThreeMFExtractorError.thumbnailTooLarge : ThreeMFExtractorError.noThumbnailFound
    }

    private static func extractThumbnailEntry(
        _ entry: Entry,
        from archive: ThreeMFArchive,
        budget: ExtractionBudget? = nil,
        cancellation: ParseCancellation? = nil
    ) throws -> Data {
        try cancellation?.check()
        guard entry.uncompressedSize <= UInt64(maxThumbnailSize) else {
            throw ThreeMFExtractorError.thumbnailTooLarge
        }
        if let budget, entry.uncompressedSize > UInt64(budget.remaining) {
            throw ThreeMFExtractorError.thumbnailTooLarge
        }
        var data = Data()
        _ = try archive.archive.extract(entry) { chunk in
            try cancellation?.check()
            if data.count + chunk.count > maxThumbnailSize {
                throw ThreeMFExtractorError.thumbnailTooLarge
            }
            try budget?.consume(chunk.count)
            data.append(chunk)
        }
        return data
    }

    private static func extractPlateJSONEntry(
        _ entry: Entry,
        from archive: ThreeMFArchive,
        cancellation: ParseCancellation? = nil
    ) throws -> Data {
        try cancellation?.check()
        guard entry.uncompressedSize <= UInt64(maxPlateJSONSize) else {
            throw ThreeMFExtractorError.thumbnailTooLarge
        }
        var data = Data()
        _ = try archive.archive.extract(entry) { chunk in
            try cancellation?.check()
            if data.count + chunk.count > maxPlateJSONSize {
                throw ThreeMFExtractorError.thumbnailTooLarge
            }
            data.append(chunk)
        }
        return data
    }

    private static func validatedPNG(_ data: Data) throws -> Data {
        do {
            try SafePNGValidator.validatePNGData(data)
        } catch SafePNGValidator.ValidationError.dimensionsTooLarge {
            throw ThreeMFExtractorError.thumbnailTooLarge
        } catch {
            throw ThreeMFExtractorError.noThumbnailFound
        }
        return data
    }

    /// Reference to a plate thumbnail inside a 3MF archive — path + index only, no data.
    /// Use `extractPlate(_:from:)` to load the PNG bytes on demand.
    public struct PlateThumbnail: Sendable, Hashable {
        /// Archive path (e.g. `Metadata/plate_1.png`) — used as a stable display label.
        public let path: String
        /// 1-based plate index parsed from the filename when present, else `nil`.
        public let index: Int?

        public init(path: String, index: Int?) {
            self.path = path
            self.index = index
        }
    }

    /// Lists plate thumbnail references in plate-index order. Lazy: does not extract
    /// PNG bytes — call `extractPlate(_:from:)` to load on demand. This avoids paying the
    /// extraction cost for plates the user never views.
    /// Returns `[]` for archives without plate metadata (common for non-Bambu 3MFs).
    public static func listPlates(from fileURL: URL) -> [PlateThumbnail] {
        guard let archive = try? ThreeMFArchive(url: fileURL) else { return [] }
        return listPlates(from: archive)
    }

    static func listPlates(from archive: ThreeMFArchive) -> [PlateThumbnail] {
        // Keep one render per plate, including plates with only an unlit or small variant.
        var byIndex: [Int: (kind: Int, path: String)] = [:]

        for entry in archive.pngEntries {
            let lower = entry.path.lowercased()
            guard lower.hasPrefix("metadata/") else { continue }
            let basename = String(lower.split(separator: "/").last ?? "")
            guard let (kind, idx) = plateRender(basename, small: false) else { continue }
            guard entry.uncompressedSize <= UInt64(maxThumbnailSize) else { continue }
            // Prefer the `plate_` render over `top_` for the same index; keep the first of a kind.
            if let existing = byIndex[idx], existing.kind <= kind {
                continue
            }
            byIndex[idx] = (kind, entry.path)
        }

        return byIndex.keys.sorted().map { idx in
            PlateThumbnail(path: byIndex[idx]!.path, index: idx)
        }
    }

    /// Extracts the PNG bytes for a single plate. **Throws** if the archive can't be
    /// opened or the entry exceeds `maxThumbnailSize`. **Returns nil** when the plate
    /// path is not present in the archive (e.g. listing was stale).
    /// Repeated calls hit `ThumbnailCache` — keyed by `<archive-path>:<plate-path>` — so
    /// cycling between plates only pays the ZIP-extract cost once per plate per file mtime.
    public static func extractPlate(
        _ plate: PlateThumbnail,
        from fileURL: URL,
        cacheOnDisk: Bool = true
    ) throws -> Data? {
        if cacheOnDisk, let cached = ThumbnailCache.cachedValidatedPNG(for: fileURL, extraKey: plate.path) {
            return cached
        }
        return try extractPlate(plate, from: ThreeMFArchive(url: fileURL), cacheOnDisk: cacheOnDisk)
    }

    static func extractPlate(
        _ plate: PlateThumbnail,
        from archive: ThreeMFArchive,
        cacheOnDisk: Bool = true
    ) throws -> Data? {
        if cacheOnDisk, let cached = ThumbnailCache.cachedValidatedPNG(for: archive.url, extraKey: plate.path) {
            return cached
        }
        guard let entry = archive.entry(plate.path) else { return nil }
        let data = try extractThumbnailEntry(entry, from: archive)
        guard !data.isEmpty else { return nil }
        let safe = try validatedPNG(data)
        if cacheOnDisk {
            ThumbnailCache.store(safe, for: archive.url, extraKey: plate.path)
        }
        return safe
    }

    /// Merges the selected plate's JSON with bounded Bambu slice and project sidecars.
    public static func extractPlateInfo(plateIndex: Int, from fileURL: URL) -> BambuPlateInfo? {
        guard let archive = try? ThreeMFArchive(url: fileURL) else { return nil }
        return extractPlateInfo(plateIndex: plateIndex, from: archive)
    }

    static func extractPlateInfo(
        plateIndex: Int, from archive: ThreeMFArchive, cancellation: ParseCancellation? = nil
    ) -> BambuPlateInfo? {
        guard (1 ... 1024).contains(plateIndex), cancellation?.isCancelled != true else { return nil }
        let fallback = extractPlateJSON(plateIndex: plateIndex, from: archive)
        return BambuPlateInfo.load(
            plateIndex: plateIndex, from: archive, fallback: fallback, cancellation: cancellation
        )
    }

    private static func extractPlateJSON(plateIndex: Int, from archive: ThreeMFArchive) -> BambuPlateInfo? {
        let candidatePaths = [
            "Metadata/plate_\(plateIndex).json",
            "Metadata/plate_\(plateIndex)/plate_\(plateIndex).json",
        ]
        for path in candidatePaths {
            guard let entry = archive.entry(path),
                  entry.uncompressedSize <= UInt64(maxPlateJSONSize),
                  let data = try? extractPlateJSONEntry(entry, from: archive)
            else { continue }
            if let info = BambuPlateInfo.parse(data) {
                return info
            }
        }
        return nil
    }

    /// Classifies a lowercased `Metadata/` PNG basename as a canonical plate render.
    /// Returns `(kind, index)` where kind 0 = `plate_<N>.png` (preferred), 1 = `top_<N>.png`.
    /// Returns nil for per-plate variants (`plate_<N>_small.png`, `plate_no_light_<N>.png`,
    /// `pick_<N>.png`, …) and non-plate PNGs — the exact-integer parse rejects any basename
    /// with an extra suffix after the number, so each real plate is counted once.
    static func plateKindAndIndex(basename: String) -> (kind: Int, index: Int)? {
        for (prefix, kind) in [("plate_", 0), ("top_", 1)] {
            guard basename.hasPrefix(prefix), basename.hasSuffix(".png") else { continue }
            let mid = basename.dropFirst(prefix.count).dropLast(4) // strip prefix and ".png"
            if let n = Int(mid), n >= 1, n <= 1024 {
                return (kind, n)
            }
        }
        return nil
    }

    private static func plateRender(_ name: String, small: Bool) -> (Int, Int)? {
        if let (kind, plate) = plateKindAndIndex(basename: name) {
            return (kind == 0 ? 1 : 3, plate)
        }
        for (prefix, suffix, rank) in [
            ("plate_no_light_", ".png", 2), ("plate_", "_no_light.png", 2),
            ("plate_", "_small.png", small ? 0 : 4),
        ] where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
            let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
            if let plate = Int(digits), (1 ... 1024).contains(plate), String(plate) == digits {
                return (rank, plate)
            }
        }
        return nil
    }

    private static func fallbackPriority(for path: String, preferredMaxPixelSize: Int?) -> Int? {
        let lower = path.lowercased()
        guard lower.hasPrefix("metadata/")
            || lower.hasPrefix("thumbnail/") || lower == "3d/metadata/thumbnail.png"
            || lower.hasPrefix("auxiliaries/.thumbnails/") else { return nil }
        let basename = String(lower.split(separator: "/").last ?? "")
        if basename.hasPrefix("pick_") { return nil }

        let small = (preferredMaxPixelSize ?? Int.max) <= 128
        if let (kind, plate) = plateRender(basename, small: small) {
            return kind == 4 ? 20000 + plate : 5 * plate + kind
        }
        if basename == "thumbnail_small.png" { return small ? 9000 : 30000 }
        if basename == "thumbnail.png" { return 10000 }
        if basename == "thumbnail_middle.png" { return 10001 }
        if basename.contains("thumbnail") { return 10002 }
        return 40000
    }
}
