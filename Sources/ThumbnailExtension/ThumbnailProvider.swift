import AppKit
import Metal
import os
import QuickLookThumbnailing
import SceneKit

private let log = Logger(subsystem: "com.andreymaltsev.3mf-quicklook", category: "thumbnail")
private let thumbnailSignposts = OSSignposter(subsystem: "com.andreymaltsev.3mf-quicklook", category: .pointsOfInterest)

class ThumbnailProvider: QLThumbnailProvider {
    /// Skip 3D rendering when no embedded PNG is available and the source file is huge.
    /// Heuristic is intentionally conservative — render time scales with mesh complexity,
    /// and a huge file is a strong proxy without us having to open the archive.
    private static let huge3MFNoEmbedThresholdBytes: Int64 = 100 * 1024 * 1024 // 100 MB
    private static let hugeSTLThresholdBytes: Int64 = 50 * 1024 * 1024 // 50 MB
    /// Finder never cancels a thumbnail request, so fallback parses stop on a deadline instead.
    private static let parseTimeout: TimeInterval = 5

    // Shared Metal device + bounded concurrency across fallback 3D SceneKit renders so a
    // Finder folder of uncached STL/G-code files cannot exhaust XPC Jetsam limits.
    #if compiler(>=6.2)
        private static let sharedMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    #else
        /// SDKs before macOS 26 lack the Sendable annotation on MTLDevice.
        private nonisolated(unsafe) static let sharedMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    #endif
    private static let sceneRenderSemaphore = DispatchSemaphore(value: 2)

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ completion: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let interval = thumbnailSignposts.beginInterval("Thumbnail reply", id: thumbnailSignposts.makeSignpostID())
        let handler: (QLThumbnailReply?, Error?) -> Void = { reply, error in
            thumbnailSignposts.endInterval("Thumbnail reply", interval)
            completion(reply, error)
        }
        let ext = request.fileURL.pathExtension.lowercased()
        let renderKey = renderCacheExtraKey(for: request)

        // Rendered PNG cache — keyed by pixel size, layout, and scale (1× vs 2×).
        if let cached = ThumbnailCache.cachedValidatedPNG(for: request.fileURL, extraKey: renderKey),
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
            renderSnapshot(
                ToolpathSceneBuilder.buildTopDownScene(from: toolpath),
                request: request, renderCacheKey: renderCacheExtraKey(for: request), handler: handler
            )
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
            archive = try ThreeMFArchive(url: request.fileURL, cancellation: cancellation)
        } catch {
            log.error("Cannot open 3MF archive for thumbnail: \(error.localizedDescription, privacy: .public)")
            handler(nil, ThreeMFExtractorError.cannotOpenArchive)
            return
        }

        let maxPx = maxPixelSize(for: request)
        let renderKey = renderCacheExtraKey(for: request)

        if maxPx > 128, let embedded = ThumbnailCache.cachedValidatedPNG(
               for: request.fileURL,
               extraKey: ThumbnailCache.embeddedThumbnailExtraKey
           ),
           let image = SafePNGValidator.cgImage(fromPNG: embedded, maxPixelSize: maxPx)
        {
            renderImageThumbnail(
                image: image,
                request: request,
                renderCacheKey: renderKey,
                handler: handler
            )
            return
        }

        // Try embedded PNG first (fast; prefers `plate_1_small.png` for <=128px Finder icons).
        if let imageData = try? ThreeMFExtractor.extractThumbnail(
               from: archive,
               cancellation: cancellation,
               preferredMaxPixelSize: maxPx
           ),
           let image = SafePNGValidator.cgImage(fromPNG: imageData, maxPixelSize: maxPx)
        {
            // Cache full-size embedded bytes under `embedded` only; skip `_small` variants so
            // later large requests still unzip the crisp plate render once.
            let embeddedData = maxPx > 128 ? imageData : nil
            renderImageThumbnail(
                image: image,
                request: request,
                renderCacheKey: renderKey,
                embeddedCacheData: embeddedData,
                handler: handler
            )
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
            if let plate = archive.gcodePlateNumbers.first,
               let path = try? archive.parsePlateToolpath(
                   plate, limits: .quickLook, cancellation: cancellation,
                   outputSegmentBudget: GCodeParser.thumbnailSegmentBudget, computesStatistics: false
               )
            {
                try cancellation.check()
                renderSnapshot(
                    ToolpathSceneBuilder.buildTopDownScene(from: path),
                    request: request, renderCacheKey: renderKey, handler: handler
                )
                return
            }
            try cancellation.check()
            let fullMesh = try ThreeMFMeshParser.parseMesh(
                from: archive,
                limits: .quickLook,
                cancellation: cancellation,
                computesNormals: false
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
            try displayMesh.computeNormals(cancellation: cancellation)
            try renderSceneThumbnail(
                mesh: displayMesh,
                request: request,
                renderCacheKey: renderKey,
                cancellation: cancellation,
                handler: handler
            )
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
            let cancellation = ParseCancellation(timeout: Self.parseTimeout)
            let mesh = try STLParser.parseMesh(
                from: request.fileURL,
                limits: .quickLook,
                cancellation: cancellation
            )
            try renderSceneThumbnail(
                mesh: mesh,
                request: request,
                renderCacheKey: renderCacheExtraKey(for: request),
                cancellation: cancellation,
                handler: handler
            )
        } catch {
            log.error("STL thumbnail parse failed: \(error.localizedDescription, privacy: .public)")
            handler(nil, error)
        }
    }

    private func maxPixelSize(for request: QLFileThumbnailRequest) -> Int {
        let maxSize = request.maximumSize
        let w = maxSize.width.isFinite ? maxSize.width : 1
        let h = maxSize.height.isFinite ? maxSize.height : 1
        let scale = request.scale.isFinite ? max(request.scale, 1) : 1
        let raw = Int((max(w, h) * scale).rounded(.up))
        return min(max(raw, 1), SafePNGValidator.maxPixelDimension)
    }

    private func thumbnailContextSize(for request: QLFileThumbnailRequest, cap: CGFloat) -> CGSize {
        let maxSize = request.maximumSize
        let w = maxSize.width.isFinite ? min(maxSize.width, cap) : cap
        let h = maxSize.height.isFinite ? min(maxSize.height, cap) : cap
        return CGSize(width: max(1, w), height: max(1, h))
    }

    private func scheduleCacheStore(_ png: Data, for url: URL, extraKey: String = "") {
        DispatchQueue.global(qos: .utility).async {
            ThumbnailCache.store(png, for: url, extraKey: extraKey)
        }
    }

    private func renderCacheExtraKey(for request: QLFileThumbnailRequest) -> String {
        let maxPx = maxPixelSize(for: request)
        let scale = request.scale.isFinite ? max(request.scale, 1) : 1
        let maxSize = request.maximumSize
        let w = maxSize.width.isFinite ? max(1, maxSize.width) : 1
        let h = maxSize.height.isFinite ? max(1, maxSize.height) : 1
        return ThumbnailCache.renderThumbnailExtraKey(
            maxPixelSize: maxPx,
            contextSize: CGSize(width: w, height: h),
            scale: scale
        )
    }

    /// Decodes at most the requested size in pixels so an embedded PNG near the 16 MP cap
    /// is never fully decoded for a Finder icon.
    private func decodedThumbnail(_ data: Data, request: QLFileThumbnailRequest) -> CGImage? {
        SafePNGValidator.cgImage(fromPNG: data, maxPixelSize: maxPixelSize(for: request))
    }

    private func renderImageThumbnail(
        image: CGImage,
        request: QLFileThumbnailRequest,
        renderCacheKey: String? = nil,
        embeddedCacheData: Data? = nil,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let maxSize = request.maximumSize
        let minSize = request.minimumSize
        let backingScale = request.scale.isFinite ? max(request.scale, 1) : 1
        // The decoded image is in pixels; contextSize is in points.
        let imageSize = CGSize(
            width: CGFloat(image.width) / backingScale,
            height: CGFloat(image.height) / backingScale
        )
        let maxW = maxSize.width.isFinite ? max(1, maxSize.width) : 1
        let maxH = maxSize.height.isFinite ? max(1, maxSize.height) : 1
        let fitScale = min(maxW / imageSize.width, maxH / imageSize.height, 1.0)
        let thumbnailSize = CGSize(width: imageSize.width * fitScale, height: imageSize.height * fitScale)

        let minW = minSize.width.isFinite ? max(1, minSize.width) : 1
        let minH = minSize.height.isFinite ? max(1, minSize.height) : 1
        let contextW = min(max(thumbnailSize.width, minW), maxW)
        let contextH = min(max(thumbnailSize.height, minH), maxH)
        let contextSize = CGSize(width: contextW, height: contextH)

        let reply = QLThumbnailReply(contextSize: contextSize) { (context: CGContext) -> Bool in
            context.interpolationQuality = .high
            let pixelW = thumbnailSize.width * backingScale
            let pixelH = thumbnailSize.height * backingScale
            let canvasW = contextSize.width * backingScale
            let canvasH = contextSize.height * backingScale
            let pixelRect = CGRect(
                x: (canvasW - pixelW) / 2,
                y: (canvasH - pixelH) / 2,
                width: pixelW,
                height: pixelH
            )
            context.draw(image, in: pixelRect)
            return true
        }
        handler(reply, nil)
        if let renderCacheKey, let png = PNGDataEncoder.encode(image) {
            scheduleCacheStore(png, for: request.fileURL, extraKey: renderCacheKey)
        }
        if let embeddedCacheData {
            scheduleCacheStore(
                embeddedCacheData,
                for: request.fileURL,
                extraKey: ThumbnailCache.embeddedThumbnailExtraKey
            )
        }
    }

    private func renderSceneThumbnail(
        mesh: MeshData,
        request: QLFileThumbnailRequest,
        renderCacheKey: String,
        cancellation: ParseCancellation? = nil,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) throws {
        let scene = SceneBuilder.buildScene(from: mesh, cancellation: cancellation)
        try cancellation?.check()
        renderSnapshot(scene, request: request, renderCacheKey: renderCacheKey, handler: handler)
    }

    private func renderSnapshot(
        _ scene: SCNScene, request: QLFileThumbnailRequest, renderCacheKey: String,
        handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let size = thumbnailContextSize(for: request, cap: 512)
        let image = snapshotScene(scene, size: size)

        let png = pngRepresentation(of: image)
        let reply = QLThumbnailReply(contextSize: size) { () -> Bool in
            image.draw(in: CGRect(origin: .zero, size: size))
            return true
        }
        handler(reply, nil)
        if let png {
            scheduleCacheStore(png, for: request.fileURL, extraKey: renderCacheKey)
        }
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
        let resolved = url.resolvingSymlinksInPath()
        guard let size = (try? resolved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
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
