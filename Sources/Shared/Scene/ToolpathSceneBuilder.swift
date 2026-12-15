import AppKit
import SceneKit
import simd

/// Builds an SCNScene from `ToolpathData`. Each layer is a child node under the
/// `toolpath` parent with its own line-primitive SCNGeometry. Lights/camera mirror
/// `SceneBuilder.buildScene`.
public enum ToolpathSceneBuilder {
    /// How segments are colored in the rendered scene.
    public enum ColorMode: Sendable, Hashable {
        /// Layer-index rainbow (default). Bottom = red, top = violet.
        case layerRainbow
        /// Travel moves gray, extrusion moves accent-colored.
        case travelVsExtrusion
        /// Heatmap by feedrate: slow = blue, fast = red.
        case feedrate
        /// Single accent color regardless of segment role.
        case uniform
        /// Bambu `; FEATURE:` / Orca `;TYPE:` classification.
        case feature
        /// Filament slot from `T` / `M620 S` (uses CONFIG palette when present).
        case filament
    }

    private static let layerNodePrefix = "layer-"
    private static let layerCountMetaPrefix = "toolpath-meta-"
    static let maxSceneLayerNodes = 2048

    private static func makeLineMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor.white
        material.isDoubleSided = true
        return material
    }

    public static func buildScene(
        from toolpath: ToolpathData,
        colorMode: ColorMode = .layerRainbow,
        visibleLayers: ClosedRange<Int>? = nil
    ) -> SCNScene {
        let scene = SCNScene()
        let modelNode = SCNNode()
        modelNode.name = "toolpath"
        attachLayerCountMetadata(to: modelNode, layerCount: toolpath.layerCount)

        let filamentPalette = toolpath.gcodeMetadata?.filamentColours ?? []
        addLayerNodes(to: modelNode, toolpath: toolpath, colorMode: colorMode, filamentPalette: filamentPalette)
        if let range = visibleLayers {
            setVisibleLayers(range: range, on: modelNode)
        }

        // 3D-print Z-up to SceneKit Y-up.
        modelNode.eulerAngles.x = -.pi / 2
        scene.rootNode.addChildNode(modelNode)

        // Center + scale to ±1 to match the rest of the app's framing convention.
        let bbox = toolpath.boundingBox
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

        // Camera (3/4 view, matching SceneBuilder.buildScene defaults) with the same
        // silhouette-fitted distance so framing is consistent across mesh and toolpath.
        // After -90° X rotation, toolpath Z-up maps to world Y and toolpath Y maps to world Z.
        let halfExtents = simd_float3(
            Float(dimsD.x * 0.5 * scaleD),
            Float(dimsD.z * 0.5 * scaleD),
            Float(dimsD.y * 0.5 * scaleD)
        )
        let cameraNode = SCNNode()
        cameraNode.name = "camera"
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.automaticallyAdjustsZRange = true
        cameraNode.camera?.projectionDirection = .vertical
        cameraNode.camera?.fieldOfView = 45
        cameraNode.position = SceneBuilder.fittedCameraPosition(
            halfExtents: halfExtents,
            direction: simd_float3(-2.5, 1.5, 4),
            fovDegrees: 45,
            fill: 0.9
        )
        cameraNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cameraNode)

        // Lights — toolpath geometry uses constant lighting so this is mostly cosmetic
        // for the background, but we keep them for parity with mesh scenes.
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 600
        scene.rootNode.addChildNode(ambient)

        scene.background.contents = NSColor.windowBackgroundColor
        return scene
    }

    /// Builds a top-down camera scene suitable for thumbnail rendering.
    public static func buildTopDownScene(
        from toolpath: ToolpathData,
        colorMode: ColorMode = .layerRainbow
    ) -> SCNScene {
        let scene = SCNScene()
        let modelNode = SCNNode(
            geometry: makeGeometry(
                toolpath: toolpath,
                colorMode: colorMode,
                visibleLayers: nil,
                filamentPalette: toolpath.gcodeMetadata?.filamentColours ?? []
            )
        )
        modelNode.name = "toolpath"

        modelNode.eulerAngles.x = -.pi / 2
        scene.rootNode.addChildNode(modelNode)

        let bbox = toolpath.boundingBox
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

        let halfExtents = simd_float3(
            Float(dimsD.x * 0.5 * scaleD),
            Float(dimsD.z * 0.5 * scaleD),
            Float(dimsD.y * 0.5 * scaleD)
        )
        let cameraNode = SCNNode()
        cameraNode.name = "camera"
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.automaticallyAdjustsZRange = true
        cameraNode.camera?.projectionDirection = .vertical
        cameraNode.camera?.fieldOfView = 45
        cameraNode.position = SceneBuilder.fittedCameraPosition(
            halfExtents: halfExtents,
            direction: simd_float3(0, 1, 0.001),
            fovDegrees: 45,
            fill: 0.9
        )
        cameraNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cameraNode)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 600
        scene.rootNode.addChildNode(ambient)

        scene.background.contents = NSColor.windowBackgroundColor
        return scene
    }

    /// Shows layers with `layerIndex <= layer` and hides the rest. Does not rebuild geometry.
    public static func setVisibleLayers(through layer: Int, on modelNode: SCNNode) {
        setVisibleLayers(range: 0 ... max(0, layer), on: modelNode)
    }

    /// Shows layers whose `layerIndex` lies inside `range` (e.g. `layer ... layer` for
    /// single-layer isolation or `0 ... layer` for cumulative scrubbing).
    public static func setVisibleLayers(range: ClosedRange<Int>, on modelNode: SCNNode) {
        let layerCount = layerCount(from: modelNode) ?? 1
        let buckets = bucketChildNodes(on: modelNode)
        for (bucket, child) in buckets.enumerated() {
            let layerRange = bucketLayerRange(bucket: bucket, layerCount: layerCount)
            let shouldHide = layerRange.upperBound < range.lowerBound || layerRange.lowerBound > range.upperBound
            if child.isHidden != shouldHide {
                child.isHidden = shouldHide
            }
        }
    }

    /// Rebuilds each layer child's line geometry with a new color mode. Preserves `isHidden`.
    public static func applyColorMode(
        _ colorMode: ColorMode,
        to modelNode: SCNNode,
        toolpath: ToolpathData
    ) {
        let layerCount = max(1, toolpath.layerCount)
        let filamentPalette = toolpath.gcodeMetadata?.filamentColours ?? []
        let (minFeed, maxFeed) = feedrateBounds(toolpath.segments, for: colorMode)
        let grouped = segmentsByBucket(toolpath.segments, layerCount: layerCount)
        let material = makeLineMaterial()
        for child in modelNode.childNodes {
            guard let bucket = bucketIndex(from: child), bucket < grouped.count else { continue }
            child.geometry = makeGeometry(
                segments: grouped[bucket],
                colorMode: colorMode,
                layerCount: layerCount,
                minFeed: minFeed,
                maxFeed: maxFeed,
                filamentPalette: filamentPalette,
                lineMaterial: material
            )
        }
    }

    // MARK: - Internals

    private static func attachLayerCountMetadata(to modelNode: SCNNode, layerCount: Int) {
        let meta = SCNNode()
        meta.name = "\(layerCountMetaPrefix)\(layerCount)"
        meta.isHidden = true
        modelNode.addChildNode(meta)
    }

    private static func layerCount(from modelNode: SCNNode) -> Int? {
        for child in modelNode.childNodes {
            guard let name = child.name, name.hasPrefix(layerCountMetaPrefix) else { continue }
            return Int(name.dropFirst(layerCountMetaPrefix.count))
        }
        return nil
    }

    private static func bucketIndex(for layerIndex: Int, layerCount: Int) -> Int {
        let lc = max(1, layerCount)
        if lc <= maxSceneLayerNodes {
            return max(0, layerIndex)
        }
        let scaled = Int(Int64(max(0, layerIndex)) * Int64(maxSceneLayerNodes) / Int64(lc))
        return min(maxSceneLayerNodes - 1, scaled)
    }

    private static func bucketLayerRange(bucket: Int, layerCount: Int) -> ClosedRange<Int> {
        let lc = max(1, layerCount)
        if lc <= maxSceneLayerNodes {
            return bucket ... bucket
        }
        let buckets = maxSceneLayerNodes
        let lower = (bucket * lc + buckets - 1) / buckets
        let upper = bucket == buckets - 1 ? lc - 1 : ((bucket + 1) * lc) / buckets - 1
        return lower ... max(lower, upper)
    }

    private static func bucketChildNodes(on modelNode: SCNNode) -> [SCNNode] {
        var nodes = [(Int, SCNNode)]()
        nodes.reserveCapacity(modelNode.childNodes.count)
        for child in modelNode.childNodes {
            guard let idx = bucketIndex(from: child) else { continue }
            nodes.append((idx, child))
        }
        nodes.sort { $0.0 < $1.0 }
        return nodes.map(\.1)
    }

    /// Builds just the line-primitive geometry. Public for callers that want a single
    /// combined geometry (e.g. tests). Interactive preview uses per-layer nodes instead.
    public static func makeGeometry(
        toolpath: ToolpathData,
        colorMode: ColorMode,
        visibleLayers: ClosedRange<Int>?,
        filamentPalette: [SIMD4<Float>] = []
    ) -> SCNGeometry {
        let filtered: [ToolpathSegment] = if let range = visibleLayers {
            toolpath.segments.filter { range.contains($0.layerIndex) }
        } else {
            toolpath.segments
        }
        let palette = filamentPalette.isEmpty ? (toolpath.gcodeMetadata?.filamentColours ?? []) : filamentPalette
        let (minFeed, maxFeed) = feedrateBounds(filtered, for: colorMode)
        let material = makeLineMaterial()
        return makeGeometry(
            segments: filtered,
            colorMode: colorMode,
            layerCount: max(1, toolpath.layerCount),
            minFeed: minFeed,
            maxFeed: maxFeed,
            filamentPalette: palette,
            lineMaterial: material
        )
    }

    private static func addLayerNodes(
        to modelNode: SCNNode,
        toolpath: ToolpathData,
        colorMode: ColorMode,
        filamentPalette: [SIMD4<Float>]
    ) {
        let layerCount = max(1, toolpath.layerCount)
        let (minFeed, maxFeed) = feedrateBounds(toolpath.segments, for: colorMode)
        let grouped = segmentsByBucket(toolpath.segments, layerCount: layerCount)
        let bucketCount = min(maxSceneLayerNodes, max(1, layerCount))
        let material = makeLineMaterial()
        for bucket in 0 ..< bucketCount where !grouped[bucket].isEmpty {
            let child = SCNNode(
                geometry: makeGeometry(
                    segments: grouped[bucket],
                    colorMode: colorMode,
                    layerCount: layerCount,
                    minFeed: minFeed,
                    maxFeed: maxFeed,
                    filamentPalette: filamentPalette,
                    lineMaterial: material
                )
            )
            child.name = layerNodeName(for: bucket)
            modelNode.addChildNode(child)
        }
    }

    private static func segmentsByBucket(
        _ segments: [ToolpathSegment],
        layerCount: Int
    ) -> [[ToolpathSegment]] {
        let bucketCount = min(maxSceneLayerNodes, max(1, layerCount))
        var grouped = [[ToolpathSegment]]()
        grouped.reserveCapacity(bucketCount)
        for _ in 0 ..< bucketCount {
            grouped.append([])
        }
        for seg in segments {
            let b = bucketIndex(for: seg.layerIndex, layerCount: layerCount)
            if b < grouped.count {
                grouped[b].append(seg)
            }
        }
        return grouped
    }

    private static func feedrateBounds(
        _ segments: [ToolpathSegment],
        for colorMode: ColorMode
    ) -> (Float, Float) {
        guard colorMode == .feedrate else { return (1, 1) }
        var minFeed = Float.infinity
        var maxFeed: Float = 0
        for seg in segments {
            let f = seg.feedrate
            guard f.isFinite else { continue }
            if f > maxFeed {
                maxFeed = f
            }
            if f > 0, f < minFeed {
                minFeed = f
            }
        }
        if !minFeed.isFinite {
            minFeed = 1
        }
        if !maxFeed.isFinite || maxFeed <= 0 {
            maxFeed = 1
        }
        return (minFeed, maxFeed)
    }

    private static func layerNodeName(for index: Int) -> String {
        "\(layerNodePrefix)\(index)"
    }

    private static func bucketIndex(from node: SCNNode) -> Int? {
        guard let name = node.name, name.hasPrefix(layerNodePrefix) else { return nil }
        return Int(name.dropFirst(layerNodePrefix.count))
    }

    private static func makeGeometry(
        segments: [ToolpathSegment],
        colorMode: ColorMode,
        layerCount: Int,
        minFeed: Float,
        maxFeed: Float,
        filamentPalette: [SIMD4<Float>],
        lineMaterial: SCNMaterial
    ) -> SCNGeometry {
        var verts: [simd_float3] = []
        verts.reserveCapacity(segments.count * 2)
        var colors: [simd_float3] = []
        colors.reserveCapacity(segments.count * 2)
        var indices: [UInt32] = []
        indices.reserveCapacity(segments.count * 2)

        for (i, seg) in segments.enumerated() {
            verts.append(seg.start)
            verts.append(seg.end)
            indices.append(UInt32(i * 2))
            indices.append(UInt32(i * 2 + 1))
            let color = pickColor(
                segment: seg,
                colorMode: colorMode,
                layerCount: layerCount,
                minFeed: minFeed,
                maxFeed: maxFeed,
                filamentPalette: filamentPalette
            )
            colors.append(color)
            colors.append(color)
        }

        let stride = MemoryLayout<simd_float3>.stride
        let vertData = verts.withUnsafeBufferPointer { Data(buffer: $0) }
        let vertSource = SCNGeometrySource(
            data: vertData,
            semantic: .vertex,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.stride,
            dataOffset: 0,
            dataStride: stride
        )

        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(
            data: colorData,
            semantic: .color,
            vectorCount: colors.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.stride,
            dataOffset: 0,
            dataStride: stride
        )

        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [vertSource, colorSource], elements: [element])
        geometry.firstMaterial = lineMaterial
        return geometry
    }

    private static func pickColor(
        segment: ToolpathSegment,
        colorMode: ColorMode,
        layerCount: Int,
        minFeed: Float,
        maxFeed: Float,
        filamentPalette: [SIMD4<Float>]
    ) -> simd_float3 {
        switch colorMode {
        case .layerRainbow:
            let t = layerCount > 1 ? Float(segment.layerIndex) / Float(layerCount - 1) : 0
            return rainbow(t: t)
        case .travelVsExtrusion:
            return segment.extrudes
                ? simd_float3(0.2, 0.6, 1.0) // accent blue
                : simd_float3(0.5, 0.5, 0.5) // gray
        case .feedrate:
            let f = segment.feedrate
            guard f.isFinite, f > 0, maxFeed > minFeed else { return simd_float3(0.5, 0.5, 0.5) }
            let t = min(max((f - minFeed) / (maxFeed - minFeed), 0), 1)
            return simd_float3(t, 0.4, 1 - t)
        case .uniform:
            return simd_float3(0.2, 0.6, 1.0)
        case .feature:
            let hue = Float(segment.featureKind.rawValue) / 13.0
            return rainbow(t: min(max(hue, 0), 1))
        case .filament:
            let slot = Int(segment.filamentIndex)
            if slot > 0, slot <= filamentPalette.count {
                let c = filamentPalette[slot - 1]
                return simd_float3(c.x, c.y, c.z)
            }
            if slot > 0 {
                let t = Float((slot - 1) % 16) / 15.0
                return rainbow(t: t)
            }
            return simd_float3(0.5, 0.5, 0.5)
        }
    }

    /// HSV-style rainbow gradient with `t` in `[0,1]` mapping red→violet.
    private static func rainbow(t: Float) -> simd_float3 {
        let h = t * 0.83 // stop before wrapping back to red
        let s: Float = 0.9
        let v: Float = 0.95
        let c = v * s
        let hPrime = h * 6
        let x = c * (1 - abs(fmod(hPrime, 2) - 1))
        let m = v - c
        let r: Float, g: Float, b: Float
        switch Int(hPrime) {
        case 0: (r, g, b) = (c, x, 0)
        case 1: (r, g, b) = (x, c, 0)
        case 2: (r, g, b) = (0, c, x)
        case 3: (r, g, b) = (0, x, c)
        case 4: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        return simd_float3(r + m, g + m, b + m)
    }
}
