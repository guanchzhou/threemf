import Foundation
import simd
import Testing
#if canImport(ThreeMFCore)
    @testable import ThreeMFCore
#endif

@Suite("MeshData crease splitting")
struct MeshDataCreaseSplitTests {
    /// Unit cube with 8 welded vertices and outward-facing triangles (two per face).
    private static func weldedCube() -> MeshData {
        MeshData(
            vertices: [
                simd_float3(0, 0, 0), simd_float3(1, 0, 0), simd_float3(1, 1, 0), simd_float3(0, 1, 0),
                simd_float3(0, 0, 1), simd_float3(1, 0, 1), simd_float3(1, 1, 1), simd_float3(0, 1, 1),
            ],
            indices: [
                0, 2, 1, 0, 3, 2, // bottom (-Z)
                4, 5, 6, 4, 6, 7, // top (+Z)
                0, 1, 5, 0, 5, 4, // front (-Y)
                3, 6, 2, 3, 7, 6, // back (+Y)
                0, 4, 7, 0, 7, 3, // left (-X)
                1, 2, 6, 1, 6, 5, // right (+X)
            ]
        )
    }

    private static func faceNormal(_ mesh: MeshData, triangle t: Int) -> simd_float3 {
        let v0 = mesh.vertices[Int(mesh.indices[t * 3])]
        let v1 = mesh.vertices[Int(mesh.indices[t * 3 + 1])]
        let v2 = mesh.vertices[Int(mesh.indices[t * 3 + 2])]
        return simd_normalize(simd_cross(v1 - v0, v2 - v0))
    }

    @Test("Cube corners split into one vertex per face with flat face normals")
    func cubeSplitsAtRightAngles() throws {
        let split = Self.weldedCube().splittingCreases()
        #expect(split.vertices.count == 24)
        #expect(split.indices.count == 36)
        let normals = try #require(split.normals)
        #expect(normals.count == split.vertices.count)
        for t in 0 ..< 12 {
            let expected = Self.faceNormal(split, triangle: t)
            for c in 0 ..< 3 {
                let n = normals[Int(split.indices[t * 3 + c])]
                #expect(simd_dot(n, expected) > 0.999)
            }
        }
    }

    @Test("Triangle order and corner positions are preserved")
    func preservesTrianglesAndPositions() {
        var mesh = Self.weldedCube()
        mesh.materials = [BaseMaterial(name: "A", color: nil), BaseMaterial(name: "B", color: nil)]
        mesh.triangleMaterials = [0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1]
        let split = mesh.splittingCreases()
        #expect(split.triangleMaterials == mesh.triangleMaterials)
        #expect(split.indices.count == mesh.indices.count)
        for i in 0 ..< mesh.indices.count {
            #expect(split.vertices[Int(split.indices[i])] == mesh.vertices[Int(mesh.indices[i])])
        }
    }

    @Test("Coplanar faces stay welded")
    func coplanarQuadStaysWelded() throws {
        let quad = MeshData(
            vertices: [
                simd_float3(0, 0, 0), simd_float3(1, 0, 0), simd_float3(1, 1, 0), simd_float3(0, 1, 0),
            ],
            indices: [0, 1, 2, 0, 2, 3]
        )
        let split = quad.splittingCreases()
        #expect(split.vertices.count == 4)
        let normals = try #require(split.normals)
        for n in normals {
            #expect(simd_dot(n, simd_float3(0, 0, 1)) > 0.999)
        }
    }

    @Test("Edges below the crease angle stay smooth")
    func widerThresholdKeepsCubeWelded() {
        let split = Self.weldedCube().splittingCreases(angleDegrees: 120)
        #expect(split.vertices.count == 8)
    }

    @Test("Out-of-range indices leave the mesh unchanged")
    func invalidIndicesAreIgnored() {
        let mesh = MeshData(
            vertices: [simd_float3(0, 0, 0), simd_float3(1, 0, 0), simd_float3(0, 1, 0)],
            indices: [0, 1, 99]
        )
        let split = mesh.splittingCreases()
        #expect(split.indices == mesh.indices)
        #expect(split.vertices.count == mesh.vertices.count)
    }

    @Test("Mixed valid and out-of-range triangles leave indices intact without zero-rewriting")
    func mixedValidAndInvalidTrianglesLeaveMeshUnchanged() {
        let mesh = MeshData(
            vertices: [simd_float3(0, 0, 0), simd_float3(1, 0, 0), simd_float3(0, 1, 0)],
            indices: [0, 1, 2, 0, 1, 99]
        )
        let split = mesh.splittingCreases()
        #expect(split.indices == mesh.indices)
        #expect(split.vertices.count == mesh.vertices.count)
    }

    /// Builds a 3-face fan around `v0 = (0,0,0)` where consecutive faces share edges `(0,2)`
    /// and `(0,3)` and have normals tilted approximately by `angles` degrees.
    private static func threeFaceFan(faceNormalAnglesDegrees angles: [Double]) -> MeshData {
        let n0 = simd_float3(Float(sin(angles[0] * .pi / 180)), 0, Float(cos(angles[0] * .pi / 180)))
        let n1 = simd_float3(Float(sin(angles[1] * .pi / 180)), 0, Float(cos(angles[1] * .pi / 180)))
        let a2 = angles[2] * .pi / 180
        let n2 = simd_normalize(simd_float3(Float(sin(a2)), 0.15, Float(cos(a2))))

        let e01 = simd_float3(0, 1, 0)
        let e00 = simd_normalize(simd_cross(e01, n0))
        var e12 = simd_normalize(simd_cross(n1, n2))
        if simd_dot(simd_cross(e01, e12), n1) < 0 {
            e12 = -e12
        }
        let e22 = simd_normalize(simd_cross(n2, e12))

        return MeshData(
            vertices: [simd_float3(0, 0, 0), e00, e01, e12, e22],
            indices: [
                0, 1, 2,
                0, 2, 3,
                0, 3, 4,
            ]
        )
    }

    @Test("Three-face smooth fan joins transitively into one smoothing group with no normal discontinuity")
    func threeFaceFanSmoothsTransitively() throws {
        // Adjacent dihedral angles are ~30° (<= 40° threshold), while face 0 vs face 2 is > 60° (> 40°).
        // Edge-connected smoothing groups must keep all 3 corners at vertex 0 in one group.
        let fan = Self.threeFaceFan(faceNormalAnglesDegrees: [0, 30, 60])
        let split = fan.splittingCreases(angleDegrees: 40)
        let normals = try #require(split.normals)

        let idx0 = split.indices[0]
        let idx1 = split.indices[3]
        let idx2 = split.indices[6]
        #expect(idx0 == idx1)
        #expect(idx1 == idx2)
        #expect(simd_dot(normals[Int(idx0)], normals[Int(idx1)]) > 0.99999)
        #expect(simd_dot(normals[Int(idx1)], normals[Int(idx2)]) > 0.99999)
    }

    @Test("Three-face fan splits across a sharp crease while keeping the smooth side welded")
    func threeFaceFanSplitsAtCrease() throws {
        // Face 0–1 is 30° (smooth), face 1–2 is ~50° (hard crease at 40° threshold).
        let fan = Self.threeFaceFan(faceNormalAnglesDegrees: [0, 30, 80])
        let split = fan.splittingCreases(angleDegrees: 40)
        let normals = try #require(split.normals)

        let idx0 = split.indices[0]
        let idx1 = split.indices[3]
        let idx2 = split.indices[6]
        #expect(idx0 == idx1)
        #expect(idx2 != idx1)
        let expectedFace2 = Self.faceNormal(fan, triangle: 2)
        #expect(simd_dot(normals[Int(idx2)], expectedFace2) > 0.999)
    }

    @Test("Pre-cancelled token aborts crease splitting and returns mesh unchanged")
    func cancelledTokenReturnsUnchanged() {
        let cube = Self.weldedCube()
        let token = ParseCancellation()
        token.cancel()
        let split = cube.splittingCreases(cancellation: token)
        #expect(split.vertices.count == cube.vertices.count)
        #expect(split.indices == cube.indices)
    }
}
