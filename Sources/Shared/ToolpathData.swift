import Foundation
import simd

/// Compact feature classification from Bambu `; FEATURE:` / Orca `;TYPE:` comments.
public enum ToolpathFeatureKind: UInt8, Sendable, Hashable {
    case unknown = 0
    case outerWall = 1
    case innerWall = 2
    case sparseInfill = 3
    case internalInfill = 4
    case topSurface = 5
    case bottomSurface = 6
    case bridge = 7
    case support = 8
    case skirt = 9
    case brim = 10
    case gapFill = 11
    case overhang = 12
}

/// Optional metadata extracted from Bambu/Orca header and config blocks and `M73` lines.
public struct GCodePrintMetadata: Sendable {
    public var machine: String?
    public var slicer: String?
    public var m73ProgressPercent: Float?
    public var m73RemainingMinutes: Float?
    public var filamentColours: [SIMD4<Float>]

    public init(
        machine: String? = nil,
        slicer: String? = nil,
        m73ProgressPercent: Float? = nil,
        m73RemainingMinutes: Float? = nil,
        filamentColours: [SIMD4<Float>] = []
    ) {
        self.machine = machine
        self.slicer = slicer
        self.m73ProgressPercent = m73ProgressPercent
        self.m73RemainingMinutes = m73RemainingMinutes
        self.filamentColours = filamentColours
    }
}

/// One straight-line move in a G-code program: `start → end`. Extrusion vs travel is
/// distinguished by `extrudes`. Feedrate is in mm/min as it appears in the G-code.
public struct ToolpathSegment: Sendable, Hashable {
    public let start: simd_float3
    public let end: simd_float3
    public let extrudes: Bool
    public let feedrate: Float
    public let layerIndex: Int
    /// Active feature from the nearest preceding `; FEATURE:` / `;TYPE:` comment.
    public let featureKind: ToolpathFeatureKind
    /// Active filament slot: `0` = unknown; `1`…`255` = tool index (1-based, from `T` / `M620 S`).
    public let filamentIndex: UInt8

    public init(
        start: simd_float3,
        end: simd_float3,
        extrudes: Bool,
        feedrate: Float,
        layerIndex: Int,
        featureKind: ToolpathFeatureKind = .unknown,
        filamentIndex: UInt8 = 0
    ) {
        self.start = start
        self.end = end
        self.extrudes = extrudes
        self.feedrate = feedrate
        self.layerIndex = layerIndex
        self.featureKind = featureKind
        self.filamentIndex = filamentIndex
    }

    /// Euclidean length of the move (mm).
    public var length: Float {
        simd_length(end - start)
    }
}

/// Parsed result of a G-code file. Independent from `MeshData` because toolpaths are
/// line-segment-oriented rather than triangle-oriented.
public struct ToolpathData: Sendable {
    public var segments: [ToolpathSegment]
    /// Total segments encountered during parsing before any `outputSegmentBudget` downsampling.
    public var totalSegmentCount: Int
    public var layerCount: Int
    public var totalExtrudedMM: Float
    public var totalTravelMM: Float
    /// Estimated print time in seconds. Sum of `length / (feedrate/60)` across segments
    /// where feedrate > 0; segments without feedrate contribute 0 time.
    public var estimatedSeconds: Double
    public var gcodeMetadata: GCodePrintMetadata?
    private var precomputedBoundingBox: BoundingBox?

    public init(
        segments: [ToolpathSegment] = [],
        totalSegmentCount: Int? = nil,
        layerCount: Int = 0,
        totalExtrudedMM: Float = 0,
        totalTravelMM: Float = 0,
        estimatedSeconds: Double = 0,
        gcodeMetadata: GCodePrintMetadata? = nil,
        precomputedBoundingBox: BoundingBox? = nil
    ) {
        self.segments = segments
        self.totalSegmentCount = totalSegmentCount ?? segments.count
        self.layerCount = layerCount
        self.totalExtrudedMM = totalExtrudedMM
        self.totalTravelMM = totalTravelMM
        self.estimatedSeconds = estimatedSeconds
        self.gcodeMetadata = gcodeMetadata
        self.precomputedBoundingBox = precomputedBoundingBox
    }

    /// Axis-aligned bounding box across all segment endpoints. O(1) when precomputed during
    /// streaming parse; falls back to O(N) over `segments` for synthesized instances.
    public var boundingBox: BoundingBox {
        if let precomputedBoundingBox {
            return precomputedBoundingBox
        }
        guard let first = segments.first?.start else {
            return BoundingBox(min: .zero, max: .zero)
        }
        var lo = first
        var hi = first
        for s in segments {
            lo = simd_min(lo, s.start)
            lo = simd_min(lo, s.end)
            hi = simd_max(hi, s.start)
            hi = simd_max(hi, s.end)
        }
        return BoundingBox(min: lo, max: hi)
    }
}
