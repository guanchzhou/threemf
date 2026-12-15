import Foundation
import simd

public extension MeshData {
    /// Faces meeting at more than this angle are treated as a hard edge and shaded separately.
    static let defaultCreaseAngleDegrees: Float = 40

    /// Above this triangle count the split is skipped (it can grow the vertex buffer up to
    /// 3 vertices per triangle), and the mesh keeps its plain smooth normals. Kept well below
    /// Quick Look's jetsam budget so untrusted high-poly files cannot spike extension memory.
    static let maxCreaseSplitTriangles = 500_000

    /// Vertices shared by more faces than this get one flat-shaded copy per face rather
    /// than the per-vertex smoothing-group search.
    private static let maxSmoothValence = 512

    /// Returns a copy whose vertices are duplicated along hard edges so each side of a
    /// crease carries its own normal.
    ///
    /// `computeNormals` gives every welded vertex one averaged normal. On CAD-style parts a
    /// corner vertex is shared by a flat face and a perpendicular wall, so its normal points
    /// diagonally and the interpolated lighting streaks across the flat face's sliver
    /// triangles. Here incident faces at each vertex are partitioned into edge-connected
    /// smoothing groups (two incident faces sharing an edge at the vertex are joined when
    /// their face normals are within `angleDegrees`), and every corner in a group shares one
    /// output vertex with the group's area-weighted average normal.
    ///
    /// Triangle order and count are preserved, so `triangleMaterials` and `trianglePlates`
    /// stay valid. Returns `self` unchanged if the mesh is empty, exceeds `maxTriangles`,
    /// contains any out-of-range vertex index, or if `cancellation` is triggered.
    func splittingCreases(
        angleDegrees: Float = MeshData.defaultCreaseAngleDegrees,
        maxTriangles: Int = MeshData.maxCreaseSplitTriangles,
        cancellation: ParseCancellation? = nil
    ) -> MeshData {
        let triCount = indices.count / 3
        let vCount = vertices.count
        let effectiveMax = min(maxTriangles, Int(Int32.max) / 3)
        guard triCount > 0, vCount > 0, triCount <= effectiveMax else { return self }
        if cancellation?.isCancelled == true { return self }
        let cosThreshold = Float(cos(Double(angleDegrees) * Double.pi / 180))
        var poller = CancellationPoller(cancellation)

        // Per-face normals: area-weighted (cross product) and unit length.
        var faceWeighted = [simd_float3](repeating: .zero, count: triCount)
        var faceUnit = [simd_float3](repeating: .zero, count: triCount)
        var faceHasNormal = [Bool](repeating: false, count: triCount)
        var offsets = [Int](repeating: 0, count: vCount + 1)
        for t in 0 ..< triCount {
            if poller.tickIsCancelled() { return self }
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { return self }
            let n = simd_cross(vertices[i1] - vertices[i0], vertices[i2] - vertices[i0])
            let len = simd_length(n)
            if len > 0, len.isFinite {
                faceWeighted[t] = n
                faceUnit[t] = n / len
                faceHasNormal[t] = true
            }
            offsets[i0 + 1] += 1
            offsets[i1 + 1] += 1
            offsets[i2 + 1] += 1
        }

        // Vertex → incident face corners, in compressed-row form.
        for v in 0 ..< vCount {
            offsets[v + 1] += offsets[v]
        }
        var cursor = offsets
        var corners = [Int32](repeating: 0, count: offsets[vCount])
        for t in 0 ..< triCount {
            if poller.tickIsCancelled() { return self }
            for c in 0 ..< 3 {
                let v = Int(indices[t * 3 + c])
                corners[cursor[v]] = Int32(t * 3 + c)
                cursor[v] += 1
            }
        }

        var newVertices: [simd_float3] = []
        var newNormals: [simd_float3] = []
        newVertices.reserveCapacity(vCount + vCount / 2)
        newNormals.reserveCapacity(vCount + vCount / 2)
        var newIndices = [UInt32](repeating: 0, count: triCount * 3)

        // Scratch buffers reused across vertices for edge-connected smoothing-group BFS.
        var tris: [Int] = []
        var otherU1: [UInt32] = []
        var otherU2: [UInt32] = []
        var visited: [Bool] = []
        var group: [Int] = []

        for v in 0 ..< vCount {
            if poller.tickIsCancelled() { return self }
            let lo = offsets[v]
            let hi = offsets[v + 1]
            let valence = hi - lo
            guard valence > 0 else { continue }
            let position = vertices[v]

            if valence > Self.maxSmoothValence {
                for a in lo ..< hi {
                    let corner = Int(corners[a])
                    let t = corner / 3
                    let n = faceHasNormal[t] ? faceUnit[t] : simd_float3(0, 0, 1)
                    let idx = UInt32(newVertices.count)
                    newVertices.append(position)
                    newNormals.append(n)
                    newIndices[corner] = idx
                }
                continue
            }

            tris.removeAll(keepingCapacity: true)
            otherU1.removeAll(keepingCapacity: true)
            otherU2.removeAll(keepingCapacity: true)
            visited.removeAll(keepingCapacity: true)
            for k in 0 ..< valence {
                let corner = Int(corners[lo + k])
                let t = corner / 3
                let c = corner % 3
                let base = t * 3
                tris.append(t)
                otherU1.append(indices[base + (c + 1) % 3])
                otherU2.append(indices[base + (c + 2) % 3])
                visited.append(false)
            }

            for start in 0 ..< valence where !visited[start] {
                group.removeAll(keepingCapacity: true)
                visited[start] = true
                group.append(start)
                var head = 0
                while head < group.count {
                    let curr = group[head]
                    head += 1
                    let currTri = tris[curr]
                    let currHasNormal = faceHasNormal[currTri]
                    let currUnit = faceUnit[currTri]
                    let cu1 = otherU1[curr]
                    let cu2 = otherU2[curr]

                    for cand in 0 ..< valence where !visited[cand] {
                        let candTri = tris[cand]
                        if candTri == currTri {
                            visited[cand] = true
                            group.append(cand)
                            continue
                        }
                        let sharesEdge =
                            cu1 == otherU1[cand] || cu1 == otherU2[cand] ||
                            cu2 == otherU1[cand] || cu2 == otherU2[cand]
                        guard sharesEdge, currHasNormal, faceHasNormal[candTri] else { continue }
                        if simd_dot(currUnit, faceUnit[candTri]) >= cosThreshold {
                            visited[cand] = true
                            group.append(cand)
                        }
                    }
                }

                var sum = simd_float3.zero
                for member in group {
                    sum += faceWeighted[tris[member]]
                }
                let len = simd_length(sum)
                let n: simd_float3 = if len > 0, len.isFinite {
                    sum / len
                } else if faceHasNormal[tris[start]] {
                    faceUnit[tris[start]]
                } else {
                    simd_float3(0, 0, 1)
                }

                let resolved = UInt32(newVertices.count)
                newVertices.append(position)
                newNormals.append(n)
                for member in group {
                    let corner = Int(corners[lo + member])
                    newIndices[corner] = resolved
                }
            }
        }

        guard !newVertices.isEmpty else { return self }
        var out = self
        out.vertices = newVertices
        out.normals = newNormals
        out.indices = newIndices
        return out
    }
}
