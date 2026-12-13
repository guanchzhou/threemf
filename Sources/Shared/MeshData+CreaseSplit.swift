import Foundation
import simd

public extension MeshData {
    /// Faces meeting at more than this angle are treated as a hard edge and shaded separately.
    static let defaultCreaseAngleDegrees: Float = 40

    /// Above this triangle count the split is skipped (it can grow the vertex buffer up to
    /// 3 vertices per triangle), and the mesh keeps its plain smooth normals.
    static let maxCreaseSplitTriangles = 3_000_000

    /// Vertices shared by more faces than this get one flat-shaded copy per face rather
    /// than the quadratic smoothing-group search.
    private static let maxSmoothValence = 512

    /// Returns a copy whose vertices are duplicated along hard edges so each side of a
    /// crease carries its own normal.
    ///
    /// `computeNormals` gives every welded vertex one averaged normal. On CAD-style parts a
    /// corner vertex is shared by a flat face and a perpendicular wall, so its normal points
    /// diagonally and the interpolated lighting streaks across the flat face's sliver
    /// triangles. Here each face corner instead gets the area-weighted average of only those
    /// incident faces within `angleDegrees` of its own face, and corners of one vertex that
    /// end up with the same normal share one output vertex.
    ///
    /// Triangle order and count are preserved, so `triangleMaterials` and `trianglePlates`
    /// stay valid.
    func splittingCreases(angleDegrees: Float = MeshData.defaultCreaseAngleDegrees) -> MeshData {
        let triCount = indices.count / 3
        let vCount = vertices.count
        guard triCount > 0, vCount > 0, triCount <= Self.maxCreaseSplitTriangles else { return self }
        let cosThreshold = Float(cos(Double(angleDegrees) * Double.pi / 180))

        // Per-face normals: area-weighted (cross product) and unit length.
        var faceWeighted = [simd_float3](repeating: .zero, count: triCount)
        var faceUnit = [simd_float3](repeating: .zero, count: triCount)
        var faceValid = [Bool](repeating: false, count: triCount)
        var offsets = [Int](repeating: 0, count: vCount + 1)
        for t in 0 ..< triCount {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            faceValid[t] = true
            let n = simd_cross(vertices[i1] - vertices[i0], vertices[i2] - vertices[i0])
            let len = simd_length(n)
            if len > 0, len.isFinite {
                faceWeighted[t] = n
                faceUnit[t] = n / len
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
        for t in 0 ..< triCount where faceValid[t] {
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

        var emittedNormals: [simd_float3] = []
        var emittedIndices: [UInt32] = []

        for v in 0 ..< vCount {
            let lo = offsets[v]
            let hi = offsets[v + 1]
            guard hi > lo else { continue }
            let position = vertices[v]
            let flatOnly = (hi - lo) > Self.maxSmoothValence
            emittedNormals.removeAll(keepingCapacity: true)
            emittedIndices.removeAll(keepingCapacity: true)

            for a in lo ..< hi {
                let corner = Int(corners[a])
                let unit = faceUnit[corner / 3]
                var n = unit
                if !flatOnly {
                    var sum = simd_float3.zero
                    for b in lo ..< hi {
                        let other = Int(corners[b]) / 3
                        if simd_dot(unit, faceUnit[other]) >= cosThreshold {
                            sum += faceWeighted[other]
                        }
                    }
                    let len = simd_length(sum)
                    if len > 0, len.isFinite {
                        n = sum / len
                    }
                }
                if simd_length_squared(n) == 0 {
                    n = simd_float3(0, 0, 1)
                }

                var target: UInt32?
                if !flatOnly {
                    for k in 0 ..< emittedNormals.count where simd_dot(emittedNormals[k], n) > 0.9999 {
                        target = emittedIndices[k]
                        break
                    }
                }
                let resolved: UInt32
                if let target {
                    resolved = target
                } else {
                    resolved = UInt32(newVertices.count)
                    newVertices.append(position)
                    newNormals.append(n)
                    emittedNormals.append(n)
                    emittedIndices.append(resolved)
                }
                newIndices[corner] = resolved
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
