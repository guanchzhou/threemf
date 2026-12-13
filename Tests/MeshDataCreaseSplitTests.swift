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
}
