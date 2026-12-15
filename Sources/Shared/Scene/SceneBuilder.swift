import AppKit
import SceneKit
import simd

public enum SceneBuilder {
    public static func buildScene(
        from mesh: MeshData,
        precomputedBounds: BoundingBox? = nil,
        cancellation: ParseCancellation? = nil
    ) -> SCNScene {
        let scene = SCNScene()

        // Geometry: build SCNGeometrySource directly from the simd_float3 buffer
        // (stride = 16 bytes, components = 3 × Float = 12 bytes; SceneKit handles padding).
        //
        // Shading uses a crease-split copy so hard edges keep separate normals per face;
        // bounds and framing below still use the original mesh.
        let shaded = (mesh.normals?.isEmpty == false)
            ? mesh.splittingCreases(cancellation: cancellation)
            : mesh
        let vertexSource = makeFloatSource(shaded.vertices, semantic: .vertex)
        var sources = [vertexSource]
        if let normals = shaded.normals, !normals.isEmpty {
            sources.append(makeFloatSource(normals, semantic: .normal))
        }

        // Build elements + materials in a single coordinated pass with pre-sized index buffers.
        let (elements, materials) = makeElementsAndMaterials(mesh: shaded)
        let geometry = SCNGeometry(sources: sources, elements: elements)
        geometry.materials = materials

        // Model node
        let modelNode = SCNNode(geometry: geometry)
        modelNode.name = "model"

        // 3D printing models use Z-up, SceneKit uses Y-up — rotate -90° around X
        modelNode.eulerAngles.x = -.pi / 2

        scene.rootNode.addChildNode(modelNode)

        // Center and scale using mesh-space bounds directly (avoids a second SceneKit
        // full-buffer vertex scan via `modelNode.boundingBox`).
        let bbox = precomputedBounds ?? mesh.boundingBox
        let lo = bbox.min
        let hi = bbox.max
        let loD = simd_double3(lo)
        let hiD = simd_double3(hi)
        let centerD = (loD + hiD) * 0.5
        modelNode.pivot = SCNMatrix4MakeTranslation(
            CGFloat(centerD.x),
            CGFloat(centerD.y),
            CGFloat(centerD.z)
        )

        let dimsD = hiD - loD
        let maxDimD = max(dimsD.x, max(dimsD.y, dimsD.z))
        let scaleD = (maxDimD >= 1e-6 && maxDimD.isFinite) ? (2.0 / maxDimD) : 1.0
        modelNode.scale = SCNVector3(CGFloat(scaleD), CGFloat(scaleD), CGFloat(scaleD))

        // Camera — front-right, slightly above (classic 3/4 view). The distance is fitted
        // to the model's silhouette so it fills ~90% of the frame, rather than a fixed
        // position that over-margins non-cubic models (e.g. tall/flat parts).
        // `bbox` is in local (Z-up) space; after the -90° X rotation, local Z maps to
        // world Y and local Y maps to world Z.
        let halfExtents = simd_float3(
            Float(dimsD.x * 0.5 * scaleD),
            Float(dimsD.z * 0.5 * scaleD),
            Float(dimsD.y * 0.5 * scaleD)
        )
        let cameraNode = SCNNode()
        cameraNode.name = "camera"
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.automaticallyAdjustsZRange = true
        // Pin the FOV to the vertical axis so framing is aspect-independent: the preview
        // pane is landscape, so vertical is the limiting dimension.
        cameraNode.camera?.projectionDirection = .vertical
        cameraNode.camera?.fieldOfView = 45
        cameraNode.position = fittedCameraPosition(
            halfExtents: halfExtents,
            direction: simd_float3(-2.5, 1.5, 4),
            fovDegrees: 45,
            fill: 0.9
        )
        cameraNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cameraNode)

        // Ambient light
        let ambientLight = SCNNode()
        ambientLight.light = SCNLight()
        ambientLight.light?.type = .ambient
        ambientLight.light?.intensity = 400
        ambientLight.light?.color = NSColor(white: 1.0, alpha: 1.0)
        scene.rootNode.addChildNode(ambientLight)

        // Key light — from upper right
        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 800
        keyLight.light?.color = NSColor(white: 1.0, alpha: 1.0)
        keyLight.position = SCNVector3(5, 8, 5)
        keyLight.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(keyLight)

        // Fill light — from lower left
        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 300
        fillLight.light?.color = NSColor(white: 1.0, alpha: 1.0)
        fillLight.position = SCNVector3(-4, -2, 3)
        fillLight.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(fillLight)

        // Background
        scene.background.contents = NSColor.windowBackgroundColor

        return scene
    }

    // MARK: - Helpers

    /// Camera position along `direction` (from the origin, where the centered model sits)
    /// that frames a box of the given half-extents so its view-plane silhouette fills
    /// roughly `fill` of the vertical field of view.
    ///
    /// Aspect-independent: it fits the smallest enclosing circle of the box's corners in
    /// the plane perpendicular to the view direction, so the result never clips vertically
    /// regardless of the pane's aspect ratio (the camera uses a `.vertical` projection).
    static func fittedCameraPosition(
        halfExtents h: simd_float3,
        direction: simd_float3,
        fovDegrees: Float,
        fill: Float
    ) -> SCNVector3 {
        let dir = simd_length(direction) > 0 ? simd_normalize(direction) : simd_float3(0, 0, 1)
        // Radius of the enclosing circle in the view plane: the largest perpendicular
        // distance from the view axis to any of the 8 box corners.
        var rPerp: Float = 0
        for sx: Float in [-1, 1] {
            for sy: Float in [-1, 1] {
                for sz: Float in [-1, 1] {
                    let corner = simd_float3(sx * h.x, sy * h.y, sz * h.z)
                    let along = simd_dot(corner, dir)
                    rPerp = max(rPerp, simd_length(corner - along * dir))
                }
            }
        }
        guard rPerp > 0 else { return SCNVector3(dir.x, dir.y, dir.z) }
        let halfFOV = (fovDegrees * .pi / 180) / 2
        // Clamp the usable angle so a degenerate fill never divides by ~0.
        let usable = max(0.05, tan(halfFOV * min(max(fill, 0.1), 1.0)))
        let dist = rPerp / usable
        return SCNVector3(dir.x * dist, dir.y * dist, dir.z * dist)
    }

    /// Wrap a `[simd_float3]` buffer as an SCNGeometrySource without per-vertex copies.
    /// stride = 16 (simd_float3 is 16-byte aligned); SceneKit reads the first 12 bytes per stride.
    private static func makeFloatSource(
        _ buffer: [simd_float3],
        semantic: SCNGeometrySource.Semantic
    ) -> SCNGeometrySource {
        let stride = MemoryLayout<simd_float3>.stride
        let data = buffer.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometrySource(
            data: data,
            semantic: semantic,
            vectorCount: buffer.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.stride,
            dataOffset: 0,
            dataStride: stride
        )
    }

    /// Builds `(elements, materials)` in one pass with pre-counted index capacities.
    private static func makeElementsAndMaterials(
        mesh: MeshData
    ) -> ([SCNGeometryElement], [SCNMaterial]) {
        let defaultMaterial = makeDefaultMaterial()
        let triCount = mesh.indices.count / 3
        guard !mesh.triangleMaterials.isEmpty,
              mesh.triangleMaterials.count == triCount,
              !mesh.materials.isEmpty
        else {
            return (
                [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)],
                [defaultMaterial]
            )
        }

        let matSlotCount = mesh.materials.count + 1
        var triCountsBySlot = [Int](repeating: 0, count: matSlotCount)
        for m in mesh.triangleMaterials {
            let slot = (m >= 0 && m < mesh.materials.count) ? (m + 1) : 0
            triCountsBySlot[slot] += 1
        }

        var usedSlotCount = 0
        for c in triCountsBySlot where c > 0 {
            usedSlotCount += 1
        }
        if usedSlotCount == 1 {
            let onlySlot = triCountsBySlot.firstIndex(where: { $0 > 0 }) ?? 0
            let onlyKey = onlySlot == 0 ? -1 : onlySlot - 1
            let material = makeMaterial(for: onlyKey, meshMaterials: mesh.materials, fallback: defaultMaterial)
            return (
                [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)],
                [material]
            )
        }

        var orderedSlots: [Int] = []
        orderedSlots.reserveCapacity(usedSlotCount)
        if triCountsBySlot[0] > 0 {
            orderedSlots.append(0)
        }
        for slot in 1 ..< matSlotCount where triCountsBySlot[slot] > 0 {
            orderedSlots.append(slot)
        }

        var slotToBucket = [Int](repeating: -1, count: matSlotCount)
        var buckets: [[UInt32]] = []
        buckets.reserveCapacity(orderedSlots.count)
        for (bucketIdx, slot) in orderedSlots.enumerated() {
            slotToBucket[slot] = bucketIdx
            var bucket: [UInt32] = []
            bucket.reserveCapacity(triCountsBySlot[slot] * 3)
            buckets.append(bucket)
        }

        for t in 0 ..< triCount {
            let m = mesh.triangleMaterials[t]
            let slot = (m >= 0 && m < mesh.materials.count) ? (m + 1) : 0
            let bucketIdx = slotToBucket[slot]
            guard bucketIdx >= 0 else { continue }
            buckets[bucketIdx].append(mesh.indices[t * 3])
            buckets[bucketIdx].append(mesh.indices[t * 3 + 1])
            buckets[bucketIdx].append(mesh.indices[t * 3 + 2])
        }

        var elements: [SCNGeometryElement] = []
        elements.reserveCapacity(orderedSlots.count)
        var materials: [SCNMaterial] = []
        materials.reserveCapacity(orderedSlots.count)
        for (bucketIdx, slot) in orderedSlots.enumerated() where !buckets[bucketIdx].isEmpty {
            let key = slot == 0 ? -1 : slot - 1
            elements.append(SCNGeometryElement(indices: buckets[bucketIdx], primitiveType: .triangles))
            materials.append(makeMaterial(for: key, meshMaterials: mesh.materials, fallback: defaultMaterial))
        }

        if elements.isEmpty {
            return (
                [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)],
                [defaultMaterial]
            )
        }
        return (elements, materials)
    }

    private static func makeMaterial(
        for key: Int,
        meshMaterials: [BaseMaterial],
        fallback: SCNMaterial
    ) -> SCNMaterial {
        guard key >= 0, key < meshMaterials.count, let color = meshMaterials[key].color else {
            return fallback
        }
        let mat = SCNMaterial()
        mat.diffuse.contents = NSColor(
            srgbRed: CGFloat(color.x),
            green: CGFloat(color.y),
            blue: CGFloat(color.z),
            alpha: CGFloat(color.w)
        )
        mat.specular.contents = NSColor(white: 0.3, alpha: 1.0)
        mat.shininess = 0.3
        mat.lightingModel = .phong
        mat.isDoubleSided = true
        return mat
    }

    /// Builds an XYZ axis gizmo (3 colored cylinders at the origin).
    /// Caller decides where to place it; the node is sized to ~0.4 units.
    public static func makeAxisGizmoNode() -> SCNNode {
        let root = SCNNode()
        root.name = "axisGizmo"
        let length: CGFloat = 0.4
        let radius: CGFloat = 0.012
        let halfF = Float(length) / 2
        let halfPi: Float = .pi / 2
        struct AxisSpec { let axis: simd_float3; let color: NSColor; let euler: SCNVector3 }
        let specs: [AxisSpec] = [
            AxisSpec(
                axis: simd_float3(1, 0, 0),
                color: .systemRed,
                euler: SCNVector3(0, 0, -halfPi)
            ),
            AxisSpec(
                axis: simd_float3(0, 1, 0),
                color: .systemGreen,
                euler: SCNVector3(0, 0, 0)
            ),
            AxisSpec(
                axis: simd_float3(0, 0, 1),
                color: .systemBlue,
                euler: SCNVector3(halfPi, 0, 0)
            ),
        ]
        for spec in specs {
            let cylinder = SCNCylinder(radius: radius, height: length)
            let mat = SCNMaterial()
            mat.diffuse.contents = spec.color
            mat.lightingModel = .constant
            cylinder.firstMaterial = mat
            let node = SCNNode(geometry: cylinder)
            node.eulerAngles = spec.euler
            // Translate halfway along the axis so the cylinder starts at origin.
            node.position = SCNVector3(spec.axis.x * halfF, spec.axis.y * halfF, spec.axis.z * halfF)
            root.addChildNode(node)
        }
        return root
    }

    /// Builds a wireframe grid plane representing the print bed.
    /// `extent` is half-width per side; `divisions` controls density; `yOffset` places the
    /// plane at the model's world-space base (defaults to `-1`).
    public static func makeBedGridNode(
        extent: Float = 1.2,
        divisions: Int = 12,
        yOffset: Float = -1
    ) -> SCNNode {
        let root = SCNNode()
        root.name = "bedGrid"
        let step = (extent * 2) / Float(divisions)
        var verts: [simd_float3] = []
        verts.reserveCapacity((divisions + 1) * 4)
        var idx: [UInt32] = []
        idx.reserveCapacity((divisions + 1) * 4)
        for i in 0 ... divisions {
            let v = -extent + Float(i) * step
            // X-aligned line
            verts.append(simd_float3(-extent, 0, v))
            verts.append(simd_float3(extent, 0, v))
            // Z-aligned line
            verts.append(simd_float3(v, 0, -extent))
            verts.append(simd_float3(v, 0, extent))
        }
        for i in 0 ..< UInt32(verts.count) {
            idx.append(i)
        }

        let stride = MemoryLayout<simd_float3>.stride
        let data = verts.withUnsafeBufferPointer { Data(buffer: $0) }
        let source = SCNGeometrySource(
            data: data,
            semantic: .vertex,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.stride,
            dataOffset: 0,
            dataStride: stride
        )
        let element = SCNGeometryElement(indices: idx, primitiveType: .line)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let mat = SCNMaterial()
        mat.diffuse.contents = NSColor.tertiaryLabelColor
        mat.lightingModel = .constant
        geometry.firstMaterial = mat
        let node = SCNNode(geometry: geometry)
        // Place the grid right at the model's bottom in SceneKit world Y.
        node.position = SCNVector3(0, CGFloat(yOffset), 0)
        root.addChildNode(node)
        return root
    }

    private static func makeDefaultMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = NSColor(white: 0.85, alpha: 1.0)
        material.specular.contents = NSColor(white: 0.3, alpha: 1.0)
        material.shininess = 0.3
        material.lightingModel = .phong
        material.isDoubleSided = true
        return material
    }
}
