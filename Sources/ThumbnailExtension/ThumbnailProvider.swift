import AppKit
import Metal
import os
import QuickLookThumbnailing
import SceneKit

private let log = Logger(subsystem: "com.andreymaltsev.3mf-quicklook", category: "thumbnail")

class ThumbnailProvider: QLThumbnailProvider {
    /// Skip 3D rendering when no embedded PNG is available and the source file is huge.
    /// Heuristic is intentionally conservative — render time scales with mesh complexity,
    /// and a huge file is a strong proxy without us having to open the archive.
    private static let huge3MFNoEmbedThresholdBytes: Int64 = 100 * 1024 * 1024 // 100 MB
    private static let hugeSTLThresholdBytes: Int64 = 50 * 1024 * 1024 // 50 MB
    /// Finder never cancels a thumbnail request, so fallback parses stop on a deadline instead.
    private static let parseTimeout: TimeInterval = 5

    /// Shared Metal device + bounded concurrency across fallback 3D SceneKit renders so a
    /// Finder folder of uncached STL/G-code files cannot exhaust XPC Jetsam limits.
    /// `MTLDevice` is thread-safe by Apple contract; `nonisolated(unsafe)` bridges SDKs prior
    /// to macOS 26 where the `MTLDevice` protocol lacked an explicit `Sendable` conformance.
    private nonisolated(unsafe) static let sharedMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private static let sceneRenderSemaphore = DispatchSemaphore(value: 2)

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let ext = request.fileURL.pathExtension.lowercased()

        // Cache check — .3mf, .stl, and .gcode write a PNG to the cache after rendering,
        // so a hit here saves the entire parse+render path on subsequent icon requests.
        if let cached = ThumbnailCache.cachedThumbnail(for: request.fileURL),
           let image = decodedThumbnail(cached, request: request)
        {
            renderImageThumbnail(image: image, request: request, handler: handler)
            return
        }

        switch ext {
        case "3mf":
            provideThumbnailFor3MF(request: request, handler: handler)
        case "stl":
            provideThumbnailForSTL(request: request, handler: handler)
        case "gcode":
            provideThumbnailForGCode(request: request, handler: handler)
        default:
            log.error("Unsupported thumbnail format: \(ext, privacy: .public)")
            handler(nil, ThreeMFExtractorError.noThumbnailFound)
        }
    }

    private func provideThumbnailForGCode(
        request: QLFileThumbnailRequest,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        // 200 MB is well above typical (10–50 MB), but a 500 MB pathological file
        // should still skip thumbnailing — the parse cost outweighs the benefit.
        // Fail closed when file size cannot be read.
        guard let fileSize = fileSizeBytes(for: request.fileURL),
              fileSize <= 200 * 1024 * 1024
        else {
            log.debug("Skipping G-code render for unreadable or huge file")
            handler(nil, nil)
            return
        }

        do {
            let toolpath = try GCodeParser.parse(
                from: request.fileURL,
                limits: .quickLook,
                cancellation: ParseCancellation(timeout: Self.parseTimeout),
                outputSegmentBudget: GCodeParser.thumbnailSegmentBudget,
                computesStatistics: false
            )
            let scene = ToolpathSceneBuilder.buildTopDownScene(from: toolpath)
            let maxSize = request.maximumSize
            let size = CGSize(width: min(maxSize.width, 512), height: min(maxSize.height, 512))
            let image = snapshotScene(scene, size: size)

            if let png = pngRepresentation(of: image) {
                ThumbnailCache.store(png, for: request.fileURL)
            }
            let reply = QLThumbnailReply(contextSize: size) { () -> Bool in
                image.draw(in: CGRect(origin: .zero, size: size))
                return true
            }
            handler(reply, nil)
        } catch {
            log.error("G-code thumbnail parse failed: \(error.localizedDescription, privacy: .public)")
            handler(nil, error)
        }
    }

    private func provideThumbnailFor3MF(
        request: QLFileThumbnailRequest,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let cancellation = ParseCancellation(timeout: Self.parseTimeout)
        let archive: ThreeMFArchive
        do {
            archive = try ThreeMFArchive(url: request.fileURL)
        } catch {
            log.error("Cannot open 3MF archive for thumbnail: \(error.localizedDescription, privacy: .public)")
            handler(nil, ThreeMFExtractorError.cannotOpenArchive)
            return
        }

        let maxPx = maxPixelSize(for: request)
        // Try embedded PNG first (fast; prefers `plate_1_small.png` for <=128px Finder icons).
        if let imageData = try? ThreeMFExtractor.extractThumbnail(
               from: archive,
               cancellation: cancellation,
               preferredMaxPixelSize: maxPx
           ),
           let image = SafePNGValidator.cgImage(fromPNG: imageData, maxPixelSize: maxPx)
        {
            // Cache full-size embedded PNGs unconditionally; skip caching `_small` icon variants
            // under the shared key so a later 512px Cover Flow request still gets crisp pixels.
            if maxPx > 128 {
                ThumbnailCache.store(imageData, for: request.fileURL)
            }
            renderImageThumbnail(image: image, request: request, handler: handler)
            return
        }

        // No embedded PNG — fall back to a 3D render. Skip render for huge or unreadable files
        // (fail closed: let Finder use a generic icon).
        guard let fileSize = fileSizeBytes(for: request.fileURL),
              fileSize <= Self.huge3MFNoEmbedThresholdBytes
        else {
            log.debug("Skipping 3D render for unreadable or huge 3MF")
            handler(nil, nil)
            return
        }

        do {
            let fullMesh = try ThreeMFMeshParser.parseMesh(
                from: archive,
                limits: .quickLook,
                cancellation: cancellation,
                computesNormals: false
            )
            var displayMesh = fullMesh.plates.count > 1 ? fullMesh.submesh(plateIndex: 0) : fullMesh
            try displayMesh.computeNormals(cancellation: cancellation)
            renderSceneThumbnail(mesh: displayMesh, request: request, handler: handler)
        } catch {
            log.error("3MF thumbnail mesh parse failed: \(error.localizedDescription, privacy: .public)")
            handler(nil, error)
        }
    }

    private func provideThumbnailForSTL(
        request: QLFileThumbnailRequest,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        guard let fileSize = fileSizeBytes(for: request.fileURL),
              fileSize <= Self.hugeSTLThresholdBytes
        else {
            log.debug("Skipping 3D render for unreadable or huge STL")
            handler(nil, nil)
            return
        }

        do {
            let mesh = try STLParser.parseMesh(
                from: request.fileURL,
                limits: .quickLook,
                cancellation: ParseCancellation(timeout: Self.parseTimeout)
            )
            renderSceneThumbnail(mesh: mesh, request: request, handler: handler)
        } catch {
            log.error("STL thumbnail parse failed: \(error.localizedDescription, privacy: .public)")
            handler(nil, error)
        }
    }

    private func maxPixelSize(for request: QLFileThumbnailRequest) -> Int {
        let maxSize = request.maximumSize
        return Int((max(maxSize.width, maxSize.height) * max(request.scale, 1)).rounded(.up))
    }

    /// Decodes at most the requested size in pixels so an embedded PNG near the 16 MP cap
    /// is never fully decoded for a Finder icon.
    private func decodedThumbnail(_ data: Data, request: QLFileThumbnailRequest) -> CGImage? {
        SafePNGValidator.cgImage(fromPNG: data, maxPixelSize: maxPixelSize(for: request))
    }

    private func renderImageThumbnail(
        image: CGImage,
        request: QLFileThumbnailRequest,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let maxSize = request.maximumSize
        let backingScale = max(request.scale, 1)
        // The decoded image is in pixels; contextSize is in points.
        let imageSize = CGSize(
            width: CGFloat(image.width) / backingScale,
            height: CGFloat(image.height) / backingScale
        )
        let scale = min(maxSize.width / imageSize.width, maxSize.height / imageSize.height, 1.0)
        let thumbnailSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)

        let reply = QLThumbnailReply(contextSize: thumbnailSize) { (context: CGContext) -> Bool in
            context.interpolationQuality = .high
            // The drawing context is in backing pixels, not points.
            let pixelRect = CGRect(
                x: 0,
                y: 0,
                width: thumbnailSize.width * backingScale,
                height: thumbnailSize.height * backingScale
            )
            context.draw(image, in: pixelRect)
            return true
        }
        handler(reply, nil)
    }

    private func renderSceneThumbnail(
        mesh: MeshData,
        request: QLFileThumbnailRequest,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let scene = SceneBuilder.buildScene(from: mesh)
        let maxSize = request.maximumSize
        let size = CGSize(width: min(maxSize.width, 512), height: min(maxSize.height, 512))
        let image = snapshotScene(scene, size: size)

        if let png = pngRepresentation(of: image) {
            ThumbnailCache.store(png, for: request.fileURL)
        }

        let reply = QLThumbnailReply(contextSize: size) { () -> Bool in
            image.draw(in: CGRect(origin: .zero, size: size))
            return true
        }
        handler(reply, nil)
    }

    private func snapshotScene(_ scene: SCNScene, size: CGSize) -> NSImage {
        Self.sceneRenderSemaphore.wait()
        defer { Self.sceneRenderSemaphore.signal() }
        return autoreleasepool {
            let renderer = SCNRenderer(device: Self.sharedMetalDevice, options: nil)
            renderer.scene = scene
            if let cam = scene.rootNode.childNode(withName: "camera", recursively: true) {
                renderer.pointOfView = cam
            }
            return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling2X)
        }
    }

    private func fileSizeBytes(for url: URL) -> Int64? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return nil
        }
        return Int64(size)
    }

    private func pngRepresentation(of image: NSImage) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return PNGDataEncoder.encode(cg)
    }
}
