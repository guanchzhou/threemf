import AppIntents
import AppKit
import Foundation
import SceneKit

/// Returns a textual summary of a .3mf, .stl, or .gcode file. Surface for Siri / Shortcuts.
struct ShowThreeMFInfo: AppIntent {
    nonisolated(unsafe) static var title: LocalizedStringResource = "Show threemf File Info"
    nonisolated(unsafe) static var description = IntentDescription(
        "Returns triangle count, vertex count, bounding box, and metadata for a .3mf, .stl, or .gcode file."
    )

    @Parameter(title: "File")
    var file: IntentFile

    static var openAppWhenRun: Bool {
        false
    }

    private static let parseCancellation = ParseCancellation(timeout: 15)

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let url = file.fileURL else {
            throw $file.needsValueError("Expected a file with an on-disk URL")
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let ext = url.pathExtension.lowercased()
        let fileName = UntrustedTextSanitizer.singleLine(url.lastPathComponent, maxScalars: 512)
        let summary: String
        switch ext {
        case "gcode":
            let toolpath = try GCodeParser.parse(
                from: url,
                limits: .quickLook,
                cancellation: Self.parseCancellation,
                outputSegmentBudget: 0,
                computesStatistics: true
            )
            let dims = toolpath.boundingBox.dimensions
            let etaSec = Int(toolpath.estimatedSeconds.rounded())
            summary = UntrustedTextSanitizer.singleLine(
                String(
                    format: "%@: %d layers, %d segments, %.1f × %.1f × %.1f mm, ~%dh %02dm est.",
                    fileName,
                    toolpath.layerCount,
                    toolpath.totalSegmentCount,
                    dims.x, dims.y, dims.z,
                    etaSec / 3600, (etaSec % 3600) / 60
                ),
                maxScalars: 512
            )
        case "stl", "3mf":
            let mesh: MeshData = ext == "stl"
                ? try STLParser.parseMesh(
                    from: url,
                    limits: .quickLook,
                    cancellation: Self.parseCancellation,
                    computesNormals: false
                )
                : try ThreeMFMeshParser.parseMesh(
                    from: url,
                    limits: .quickLook,
                    cancellation: Self.parseCancellation,
                    computesNormals: false,
                    decodesColors: false
                )
            let stats = mesh.statistics()
            let dims = stats.boundingBox.dimensions
            var s = String(
                format: "%@: %d triangles, %d vertices, %.1f × %.1f × %.1f mm, volume %.1f cm³",
                fileName,
                mesh.indices.count / 3,
                mesh.vertices.count,
                dims.x, dims.y, dims.z,
                stats.volume / 1000
            )
            if let app = mesh.metadata?.application {
                let safeApp = UntrustedTextSanitizer.singleLine(app, maxScalars: 512)
                s += " (sliced with \(safeApp))"
            }
            summary = UntrustedTextSanitizer.singleLine(s, maxScalars: 512)
        default:
            throw $file.needsValueError("Expected a .3mf, .stl, or .gcode file")
        }
        return .result(dialog: IntentDialog(stringLiteral: summary))
    }
}

/// Renders a PNG thumbnail of a .3mf, .stl, or .gcode file at a specified size. Surface for Shortcuts.
struct RenderThreeMFThumbnail: AppIntent {
    nonisolated(unsafe) static var title: LocalizedStringResource = "Render threemf Thumbnail"
    nonisolated(unsafe) static var description = IntentDescription(
        "Renders a PNG thumbnail of a .3mf, .stl, or .gcode file at the requested size."
    )

    /// Matches CLI.maxThumbnailSize — caps SCNRenderer.snapshot memory.
    private static let maxThumbnailSize = 4096

    @Parameter(title: "File")
    var file: IntentFile

    @Parameter(title: "Size", default: 512)
    var size: Int

    static var openAppWhenRun: Bool {
        false
    }

    private static let parseCancellation = ParseCancellation(timeout: 15)

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard size > 0, size <= Self.maxThumbnailSize else {
            throw $size.needsValueError("Expected size between 1 and \(Self.maxThumbnailSize)")
        }
        guard let url = file.fileURL else {
            throw $file.needsValueError("Expected a file with an on-disk URL")
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let ext = url.pathExtension.lowercased()
        let scene: SCNScene
        switch ext {
        case "stl":
            let mesh = try STLParser.parseMesh(
                from: url,
                limits: .quickLook,
                cancellation: Self.parseCancellation
            )
            scene = SceneBuilder.buildScene(from: mesh)
        case "3mf":
            let fullMesh = try ThreeMFMeshParser.parseMesh(
                from: url,
                limits: .quickLook,
                cancellation: Self.parseCancellation
            )
            var displayMesh = fullMesh
            if fullMesh.plates.count > 1 {
                let plateZero = fullMesh.submesh(plateIndex: 0)
                if plateZero.indices.isEmpty {
                    if let idx = (0 ..< fullMesh.plates.count).first(where: {
                        !fullMesh.submesh(plateIndex: $0).indices.isEmpty
                    }) {
                        displayMesh = fullMesh.submesh(plateIndex: idx)
                    }
                } else {
                    displayMesh = plateZero
                }
            }
            scene = SceneBuilder.buildScene(from: displayMesh)
        case "gcode":
            let toolpath = try GCodeParser.parse(
                from: url,
                limits: .quickLook,
                cancellation: Self.parseCancellation,
                outputSegmentBudget: GCodeParser.thumbnailSegmentBudget,
                computesStatistics: false
            )
            scene = ToolpathSceneBuilder.buildTopDownScene(from: toolpath)
        default:
            throw $file.needsValueError("Expected a .3mf, .stl, or .gcode file")
        }
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        if let cam = scene.rootNode.childNode(withName: "camera", recursively: true) {
            renderer.pointOfView = cam
        }
        let pixelSize = CGSize(width: size, height: size)
        let image = renderer.snapshot(atTime: 0, with: pixelSize, antialiasingMode: .multisampling2X)

        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let pngData = PNGDataEncoder.encode(cg)
        else {
            throw NSError(
                domain: "RenderThreeMFThumbnail",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode thumbnail PNG"]
            )
        }
        let outName = UntrustedTextSanitizer.singleLine(
            url.deletingPathExtension().lastPathComponent,
            maxScalars: 256
        )
        return .result(value: IntentFile(
            data: pngData,
            filename: "\(outName).png"
        ))
    }
}

/// Registers our intents as App Shortcuts so they appear in the Shortcuts app + Siri.
struct ThreeMFAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ShowThreeMFInfo(),
            phrases: ["Show \(.applicationName) info"],
            shortTitle: "threemf Info",
            systemImageName: "cube"
        )
        AppShortcut(
            intent: RenderThreeMFThumbnail(),
            phrases: ["Render \(.applicationName) thumbnail"],
            shortTitle: "threemf Thumbnail",
            systemImageName: "photo"
        )
    }
}
