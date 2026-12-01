import Foundation

/// Per-surface caps for parsing 3D-print files. Quick Look and Spotlight use tighter
/// budgets than the headless CLI so extension processes stay within jetsam limits.
public struct ResourceLimits: Sendable {
    /// Aggregate uncompressed byte budget across all `.model` XML streams in a 3MF archive.
    /// Component `.model` files are scanned in bounded batches and discarded immediately, so
    /// peak live XML memory stays well below this total while multi-plate Bambu/MakerWorld
    /// projects (whose ASCII XML is ~6x larger than binary mesh data) still parse in full.
    public var maxModelExtractBytes: UInt64
    /// Maximum uncompressed size of any single `.model` entry held in memory at once.
    public var maxSingleModelExtractBytes: UInt64
    public var maxMetadataSidecarBytes: UInt64
    public var maxVertices: Int
    public var maxTriangles: Int
    public var maxSTLTriangles: Int
    public var maxSTLFileBytes: Int
    public var maxGCodeFileBytes: Int
    public var maxGCodeSegments: Int
    /// Cap on segments kept for interactive Quick Look display. The parser still walks
    /// the whole file (layer indexes + length/ETA stats) when this budget is set.
    public var previewGCodeSegments: Int

    public init(
        maxModelExtractBytes: UInt64,
        maxSingleModelExtractBytes: UInt64? = nil,
        maxMetadataSidecarBytes: UInt64,
        maxVertices: Int,
        maxTriangles: Int,
        maxSTLTriangles: Int,
        maxSTLFileBytes: Int,
        maxGCodeFileBytes: Int,
        maxGCodeSegments: Int,
        previewGCodeSegments: Int
    ) {
        self.maxModelExtractBytes = maxModelExtractBytes
        self.maxSingleModelExtractBytes = maxSingleModelExtractBytes ?? maxModelExtractBytes
        self.maxMetadataSidecarBytes = maxMetadataSidecarBytes
        self.maxVertices = maxVertices
        self.maxTriangles = maxTriangles
        self.maxSTLTriangles = maxSTLTriangles
        self.maxSTLFileBytes = maxSTLFileBytes
        self.maxGCodeFileBytes = maxGCodeFileBytes
        self.maxGCodeSegments = maxGCodeSegments
        self.previewGCodeSegments = previewGCodeSegments
    }

    public static let cli = ResourceLimits(
        maxModelExtractBytes: 2 * 1024 * 1024 * 1024,
        maxSingleModelExtractBytes: 512 * 1024 * 1024,
        maxMetadataSidecarBytes: 8 * 1024 * 1024,
        maxVertices: 50_000_000,
        maxTriangles: 100_000_000,
        maxSTLTriangles: 50_000_000,
        maxSTLFileBytes: 2 * 1024 * 1024 * 1024,
        maxGCodeFileBytes: 500 * 1024 * 1024,
        maxGCodeSegments: 20_000_000,
        previewGCodeSegments: 20_000_000
    )

    public static let quickLook = ResourceLimits(
        maxModelExtractBytes: 512 * 1024 * 1024,
        maxSingleModelExtractBytes: 128 * 1024 * 1024,
        maxMetadataSidecarBytes: 4 * 1024 * 1024,
        maxVertices: 10_000_000,
        maxTriangles: 20_000_000,
        maxSTLTriangles: 10_000_000,
        maxSTLFileBytes: 100 * 1024 * 1024,
        maxGCodeFileBytes: 200 * 1024 * 1024,
        maxGCodeSegments: 2_000_000,
        previewGCodeSegments: 131_072
    )

    /// Spotlight mesh/toolpath indexing for files under the large-file fast-path threshold.
    public static let spotlight = ResourceLimits(
        maxModelExtractBytes: 256 * 1024 * 1024,
        maxSingleModelExtractBytes: 80 * 1024 * 1024,
        maxMetadataSidecarBytes: 4 * 1024 * 1024,
        maxVertices: 10_000_000,
        maxTriangles: 20_000_000,
        maxSTLTriangles: 10_000_000,
        maxSTLFileBytes: 100 * 1024 * 1024,
        maxGCodeFileBytes: 200 * 1024 * 1024,
        maxGCodeSegments: 2_000_000,
        previewGCodeSegments: 131_072
    )
}
