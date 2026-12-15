import Dispatch
import Foundation
import os
import simd

/// One material from `<basematerials>` in the 3MF model.
public struct BaseMaterial: Sendable, Hashable {
    public let name: String
    /// RGBA in 0...1 range. `nil` = inherit default.
    public let color: SIMD4<Float>?

    public init(name: String, color: SIMD4<Float>?) {
        self.name = name
        self.color = color
    }
}

/// One print plate in a Bambu/Orca multi-plate 3MF, surfaced so the preview can render
/// and label plates individually. Derived from `Metadata/model_settings.config`.
public struct PlateInfo: Sendable, Hashable {
    /// 1-based plate id (`plater_id`).
    public let id: Int
    /// Human label (`plater_name`), e.g. "Body and Head". May be empty.
    public let name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

/// Axis-aligned bounding box of a mesh in its source coordinate space (3D-print conventions: mm).
public struct BoundingBox: Sendable, Hashable {
    public let min: simd_float3
    public let max: simd_float3

    public init(min: simd_float3, max: simd_float3) {
        self.min = min
        self.max = max
    }

    /// `max - min`. `(.zero, .zero)` for an empty mesh, so dimensions are `.zero`.
    public var dimensions: simd_float3 {
        max - min
    }
}

/// Standard 3MF `<metadata>` fields plus any unrecognized keys preserved verbatim.
/// Only present for `.3mf` files; `.stl` has no metadata.
public struct ThreeMFMetadata: Sendable, Hashable {
    public var application: String?
    public var creationDate: String?
    public var modificationDate: String?
    public var title: String?
    public var designer: String?
    /// Other 3MF metadata keys (`Description`, `LicenseTerms`, slicer-specific…) preserved as-is.
    public var other: [String: String]

    public init(
        application: String? = nil,
        creationDate: String? = nil,
        modificationDate: String? = nil,
        title: String? = nil,
        designer: String? = nil,
        other: [String: String] = [:]
    ) {
        self.application = application
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.title = title
        self.designer = designer
        self.other = other
    }

    public var isEmpty: Bool {
        application == nil && creationDate == nil && modificationDate == nil
            && title == nil && designer == nil && other.isEmpty
    }
}

public struct MeshData: Sendable {
    public var vertices: [simd_float3]
    public var indices: [UInt32]
    public var normals: [simd_float3]?
    /// Optional materials and per-triangle material indices.
    /// When present, SceneBuilder emits one SCNGeometryElement per material.
    public var materials: [BaseMaterial] = []
    /// Length is `indices.count / 3`. Index into `materials`. `-1` = default material.
    public var triangleMaterials: [Int] = []
    /// Per-triangle plate index into `plates` (0-based). `-1` = unassigned / single-plate.
    /// When non-empty, length is `indices.count / 3`. Lets the preview render one plate at a time.
    public var trianglePlates: [Int] = []
    /// Print plates in display order. Empty or single-element ⇒ no plate switching.
    public var plates: [PlateInfo] = []
    /// Optional 3MF metadata. `nil` for STL or 3MF files with no `<metadata>` tags.
    public var metadata: ThreeMFMetadata?

    public init(
        vertices: [simd_float3],
        indices: [UInt32],
        normals: [simd_float3]? = nil,
        materials: [BaseMaterial] = [],
        triangleMaterials: [Int] = [],
        trianglePlates: [Int] = [],
        plates: [PlateInfo] = [],
        metadata: ThreeMFMetadata? = nil
    ) {
        self.vertices = vertices
        self.indices = indices
        self.normals = normals
        self.materials = materials
        self.triangleMaterials = triangleMaterials
        self.trianglePlates = trianglePlates
        self.plates = plates
        self.metadata = metadata
    }

    /// Signed mesh volume via the divergence theorem (sum of signed tetrahedral volumes).
    /// Result is in cubic mesh-space units (mm³ for typical 3D-print files). For closed,
    /// outward-oriented meshes this is positive and matches the printed-part volume; for
    /// non-manifold or inverted meshes the value can be wrong but never crashes. O(N).
    public var volume: Float {
        var sixV: Float = 0
        let count = indices.count / 3
        for t in 0 ..< count {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vertices.count, i1 < vertices.count, i2 < vertices.count else { continue }
            let v0 = vertices[i0]
            let v1 = vertices[i1]
            let v2 = vertices[i2]
            sixV += simd_dot(v0, simd_cross(v1, v2))
        }
        return abs(sixV) / 6
    }

    /// Single-walk computation of bounding box AND volume — saves one O(N) traversal
    /// over `boundingBox` and `volume` accessed separately. Use this when both are
    /// needed in the same UI pass.
    public func statistics() -> (boundingBox: BoundingBox, volume: Float) {
        guard let first = vertices.first(where: { coordFinite($0) }) else {
            return (BoundingBox(min: .zero, max: .zero), 0)
        }
        var lo = first
        var hi = first
        for v in vertices.dropFirst() where coordFinite(v) {
            lo = simd_min(lo, v)
            hi = simd_max(hi, v)
        }
        let dims = hi - lo
        guard dims.x.isFinite, dims.y.isFinite, dims.z.isFinite else {
            return (BoundingBox(min: .zero, max: .zero), 0)
        }

        var sixV: Float = 0
        let count = indices.count / 3
        for t in 0 ..< count {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vertices.count, i1 < vertices.count, i2 < vertices.count else { continue }
            let v0 = vertices[i0]
            let v1 = vertices[i1]
            let v2 = vertices[i2]
            guard coordFinite(v0), coordFinite(v1), coordFinite(v2) else { continue }
            sixV += simd_dot(v0, simd_cross(v1, v2))
        }
        let volume = abs(sixV) / 6
        let safeVolume = volume.isFinite ? volume : 0
        return (BoundingBox(min: lo, max: hi), safeVolume)
    }

    @inline(__always)
    private func coordFinite(_ v: simd_float3) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }

    /// Axis-aligned bounding box of `vertices` in mesh-space units. O(N).
    /// `(min: .zero, max: .zero)` for empty meshes.
    public var boundingBox: BoundingBox {
        guard let first = vertices.first else {
            return BoundingBox(min: .zero, max: .zero)
        }
        var lo = first
        var hi = first
        for v in vertices.dropFirst() {
            lo = simd_min(lo, v)
            hi = simd_max(hi, v)
        }
        return BoundingBox(min: lo, max: hi)
    }

    /// Populated plates in display order. An empty list means preview the full mesh.
    var previewPlateIndices: [Int] {
        guard plates.count > 1 else { return [] }
        var populated = Set<Int>()
        for index in trianglePlates where plates.indices.contains(index) {
            populated.insert(index)
            if populated.count == plates.count { break }
        }
        return plates.indices.filter { populated.contains($0) }
    }

    /// Extracts the triangles belonging to a single plate (by `trianglePlates` index) into
    /// a standalone mesh with compacted, re-indexed vertices and normals. Materials are
    /// preserved (indices still valid); `plates` is carried over for labeling.
    ///
    /// Returns `self` unchanged when there's no plate tagging. The compaction matters for
    /// framing: SceneKit derives the model's bounding box from the vertex buffer, so unused
    /// vertices from other plates would otherwise inflate it and shrink the view.
    public func submesh(plateIndex: Int) -> MeshData {
        guard !trianglePlates.isEmpty else { return self }
        let triCount = indices.count / 3
        let hasNormals = (normals?.isEmpty == false)
        let hasMats = !triangleMaterials.isEmpty

        var matchCount = 0
        for t in 0 ..< triCount where t < trianglePlates.count && trianglePlates[t] == plateIndex {
            matchCount += 1
        }

        var remap = [UInt32](repeating: .max, count: vertices.count)
        var newVertices: [simd_float3] = []
        newVertices.reserveCapacity(min(vertices.count, matchCount * 3))
        var newNormals: [simd_float3] = []
        if hasNormals {
            newNormals.reserveCapacity(min(vertices.count, matchCount * 3))
        }
        var newIndices: [UInt32] = []
        newIndices.reserveCapacity(matchCount * 3)
        var newTriMats: [Int] = []
        if hasMats {
            newTriMats.reserveCapacity(matchCount)
        }

        for t in 0 ..< triCount where t < trianglePlates.count && trianglePlates[t] == plateIndex {
            let base = t * 3
            let i0 = indices[base]
            let i1 = indices[base + 1]
            let i2 = indices[base + 2]
            guard Int(i0) < vertices.count, Int(i1) < vertices.count, Int(i2) < vertices.count else {
                continue
            }
            var triRemapped: [UInt32] = []
            triRemapped.reserveCapacity(3)
            for old in [i0, i1, i2] {
                let mapped: UInt32
                let slot = Int(old)
                if remap[slot] != .max {
                    mapped = remap[slot]
                } else {
                    mapped = UInt32(newVertices.count)
                    remap[slot] = mapped
                    newVertices.append(vertices[slot])
                    if hasNormals, slot < normals!.count {
                        newNormals.append(normals![slot])
                    }
                }
                triRemapped.append(mapped)
            }
            guard triRemapped.count == 3 else { continue }
            newIndices.append(triRemapped[0])
            newIndices.append(triRemapped[1])
            newIndices.append(triRemapped[2])
            if hasMats, t < triangleMaterials.count {
                newTriMats.append(triangleMaterials[t])
            }
        }

        var sub = MeshData(
            vertices: newVertices,
            indices: newIndices,
            normals: (hasNormals && newNormals.count == newVertices.count) ? newNormals : nil
        )
        sub.materials = materials
        sub.triangleMaterials = newTriMats
        sub.plates = plates
        sub.metadata = metadata
        return sub
    }

    /// Maximum scratch memory for per-chunk normal accumulators (32 MB).
    static let maxNormalScratchBytes = 32 * 1024 * 1024

    /// Computes how many parallel chunks fit inside `maxScratchBytes` for `vertexCount` vertices,
    /// using overflow-safe arithmetic. Returns `1` when parallel scratch would exceed the budget.
    static func parallelNormalChunkCount(
        vertexCount: Int,
        triangleCount: Int,
        processorCount: Int = ProcessInfo.processInfo.activeProcessorCount,
        maxScratchBytes: Int = maxNormalScratchBytes
    ) -> Int {
        guard vertexCount > 0, triangleCount >= 50000, maxScratchBytes > 0 else { return 1 }
        let stride = MemoryLayout<simd_float3>.stride
        let (bytesPerChunk, overflow) = vertexCount.multipliedReportingOverflow(by: stride)
        guard !overflow, bytesPerChunk > 0 else { return 1 }
        let budgetChunks = maxScratchBytes / bytesPerChunk
        guard budgetChunks > 1 else { return 1 }
        let cores = max(1, processorCount)
        let desired = min(cores * 2, max(1, triangleCount / 25000))
        return min(desired, budgetChunks)
    }

    /// Computes per-vertex normals by accumulating face normals.
    /// Parallelizes across CPU cores using per-thread scratch buffers and a final reduce.
    public mutating func computeNormals(
        progress: ((Float) -> Void)? = nil,
        cancellation: ParseCancellation? = nil
    ) throws {
        let count = vertices.count
        let totalTriangles = indices.count / 3
        guard count > 0, totalTriangles > 0 else {
            normals = []
            progress?(1.0)
            return
        }

        let chunks = Self.parallelNormalChunkCount(
            vertexCount: count,
            triangleCount: totalTriangles
        )
        let (total, totalOverflow) = chunks.multipliedReportingOverflow(by: count)

        // Single-threaded path for small meshes or when scratch memory would exceed budget.
        if chunks <= 1 || totalOverflow || total <= 0 {
            normals = try computeNormalsSerial(progress: progress, cancellation: cancellation)
            return
        }

        // Hoist into immutable locals so the concurrent block doesn't capture inout self.
        // Arrays are COW — these are zero-copy references to the same storage.
        let verticesLocal = vertices
        let indicesLocal = indices
        nonisolated(unsafe) let progressLocal = progress

        try cancellation?.check()

        // Per-chunk scratch as a flat raw allocation. Each chunk writes to a disjoint
        // [chunkIdx * count, (chunkIdx + 1) * count) range, so the captured base
        // pointer is safe to share across threads even though the compiler can't prove it.
        let flat = UnsafeMutablePointer<simd_float3>.allocate(capacity: total)
        flat.initialize(repeating: .zero, count: total)
        defer {
            flat.deinitialize(count: total)
            flat.deallocate()
        }
        nonisolated(unsafe) let flatBase = flat

        let reported = OSAllocatedUnfairLock(initialState: 0)
        let reportInterval = max(chunks / 20, 1)

        DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
            let start = (totalTriangles * chunkIdx) / chunks
            let end = (totalTriangles * (chunkIdx + 1)) / chunks
            let local = flatBase.advanced(by: chunkIdx * count)
            verticesLocal.withUnsafeBufferPointer { vPtr in
                indicesLocal.withUnsafeBufferPointer { iPtr in
                    var poller = CancellationPoller(cancellation)
                    for t in start ..< end {
                        if poller.tickIsCancelled() {
                            return
                        }
                        let i0 = Int(iPtr[t * 3])
                        let i1 = Int(iPtr[t * 3 + 1])
                        let i2 = Int(iPtr[t * 3 + 2])
                        guard i0 < count, i1 < count, i2 < count else { continue }
                        let v0 = vPtr[i0]
                        let v1 = vPtr[i1]
                        let v2 = vPtr[i2]
                        let n = simd_cross(v1 - v0, v2 - v0)
                        local[i0] += n
                        local[i1] += n
                        local[i2] += n
                    }
                }
            }

            if let progressLocal {
                let count = reported.withLock { state -> Int in
                    state += 1
                    return state
                }
                if count % reportInterval == 0 || count == chunks {
                    progressLocal(Float(count) / Float(chunks))
                }
            }
        }

        // Chunks that noticed cancellation returned with partial sums, so the reduce below
        // would produce wrong normals. Bail before it runs.
        try cancellation?.check()

        let vPerChunk = (count + chunks - 1) / chunks
        normals = [simd_float3](unsafeUninitializedCapacity: count) { outBuffer, initializedCount in
            guard let outBase = outBuffer.baseAddress else {
                initializedCount = 0
                return
            }
            nonisolated(unsafe) let dst = outBase
            DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
                let vStart = chunkIdx * vPerChunk
                let vEnd = min(count, vStart + vPerChunk)
                guard vStart < vEnd else { return }
                for i in vStart ..< vEnd {
                    var n = simd_float3.zero
                    for c in 0 ..< chunks {
                        n += flatBase[c * count + i]
                    }
                    let len = simd_length(n)
                    if len > 0, len.isFinite, n.x.isFinite, n.y.isFinite, n.z.isFinite {
                        dst[i] = n / len
                    } else {
                        dst[i] = simd_float3(0, 1, 0)
                    }
                }
            }
            initializedCount = count
        }
        progress?(1.0)
    }

    private func computeNormalsSerial(
        progress: ((Float) -> Void)?,
        cancellation: ParseCancellation?
    ) throws -> [simd_float3] {
        let count = vertices.count
        var accum = [simd_float3](repeating: .zero, count: count)

        let totalTriangles = indices.count / 3
        let reportInterval = max(totalTriangles / 20, 1)
        var poller = CancellationPoller(cancellation)

        for t in 0 ..< totalTriangles {
            try poller.tick()
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < count, i1 < count, i2 < count else { continue }
            let normal = simd_cross(vertices[i1] - vertices[i0], vertices[i2] - vertices[i0])
            accum[i0] += normal
            accum[i1] += normal
            accum[i2] += normal
            if let progress, t % reportInterval == 0 {
                progress(Float(t) / Float(totalTriangles))
            }
        }

        for i in 0 ..< count {
            let n = accum[i]
            let len = simd_length(n)
            if len > 0, len.isFinite, n.x.isFinite, n.y.isFinite, n.z.isFinite {
                accum[i] = n / len
            } else {
                accum[i] = simd_float3(0, 1, 0)
            }
        }

        progress?(1.0)
        return accum
    }
}
