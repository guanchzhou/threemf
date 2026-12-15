import Cocoa
import os
import QuickLookUI
import SceneKit
import simd

private let log = Logger(subsystem: "com.andreymaltsev.3mf-quicklook", category: "preview")
private let previewSignposts = OSSignposter(subsystem: "com.andreymaltsev.3mf-quicklook", category: .pointsOfInterest)

/// The one `ThreeMFArchive` opened for a previewed file. `ThreeMFArchive` is not thread-safe,
/// so the archive is opened and used only on `queue`.
private final class PreviewArchiveSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.andreymaltsev.3mf-quicklook.preview.archive", qos: .userInitiated)
    private var archive: ThreeMFArchive?

    init(url: URL, cancellation: ParseCancellation) {
        queue.async {
            self.archive = try? ThreeMFArchive(url: url, cancellation: cancellation)
        }
    }

    /// Runs `body` on the session queue with the archive, or nil when it cannot be opened.
    func async(_ body: @escaping @Sendable (ThreeMFArchive?) -> Void) {
        queue.async {
            body(self.archive)
        }
    }
}

enum PreviewError: Error, LocalizedError {
    case unsupportedFormat
    case meshLoadFailed(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            String(localized: "Unsupported file format")
        case let .meshLoadFailed(underlying):
            String(
                format: String(localized: "Failed to load mesh: %@"),
                underlying.localizedDescription
            )
        }
    }
}

/// Prepared off-main-thread mesh scene bundle ready to attach to `ZoomSCNView` in O(1).
private struct PreparedMeshScene: @unchecked Sendable {
    let fullMesh: MeshData
    let displayBounds: BoundingBox
    let scene: SCNScene
    let stats: HUDStats
}

/// Prepared off-main-thread G-code toolpath scene bundle.
private struct PreparedToolpathScene: @unchecked Sendable {
    let toolpath: ToolpathData
    let scene: SCNScene
}

/// Single cohesive value holding all per-file preview state so switching files or dismissing
/// Quick Look resets everything atomically with zero cross-file leakage.
private struct PreviewContentState {
    var fileSizeBytes: Int64 = 0
    var loadedMesh: MeshData?
    var loadedToolpath: ToolpathData?
    var activeMeshBounds: BoundingBox?
    var plates: [ThreeMFExtractor.PlateThumbnail] = []
    var meshPlates: [PlateInfo] = []
    var slicedPlates: [Int] = []
    var requestedSliceIndex: Int?
    var currentPlateIndex: Int = 0
    var plateInfoByNumber: [Int: BambuPlateInfo] = [:]
    var plateInfoRequested: Set<Int> = []
    var listingRequested = false
    var listing: MakerWorldListing?
    var hudStats: HUDStats?
    var defaultCameraPosition: SCNVector3?
    var singleLayerOnly = false
    var toolpathColorMode: ToolpathSceneBuilder.ColorMode = .layerRainbow
    var showsAxisGizmo = false
    var showsBedGrid = false
    var plateImagesByIndex: [Int: NSImage] = [:]
    var preparedPlateScenes: [Int: PreparedMeshScene] = [:]
}

@MainActor
class PreviewViewController: NSViewController, @preconcurrency QLPreviewingController {
    static let showsInfoHUDDefaultsKey = "showsInfoHUD"

    /// File-size threshold below which we skip the embedded-thumbnail path entirely
    /// and load the 3D scene directly. Small 3MFs parse in well under a second.
    private static let autoLoad3DSizeThreshold: Int64 = 2 * 1024 * 1024 // 2 MB

    let userDefaults: UserDefaults

    private(set) var isHUDVisible: Bool

    private var state = PreviewContentState()
    /// Set for `.3mf` previews only.
    private var archiveSession: PreviewArchiveSession?

    private weak var scnView: ZoomSCNView?
    private weak var hudView: HUDOverlay?
    private weak var helpView: HelpOverlay?
    private weak var helpBadgeButton: NSButton?
    private(set) weak var infoBadgeButton: NSButton?
    private weak var helpClickRecognizer: NSClickGestureRecognizer?
    private weak var plateImageView: NSImageView?
    private weak var plateLabel: NSTextField?
    private weak var show3DButton: Show3DButton?
    private var axisGizmoNode: SCNNode?
    private var bedGridNode: SCNNode?
    private weak var toolpathModelNode: SCNNode?
    private weak var layerScrubber: LayerScrubber?
    private var animationTask: Task<Void, Never>?

    private var hudAnimationGeneration: UInt64 = 0
    private var plateSwitchGeneration: UInt64 = 0
    private var plateSwitchCancellation: ParseCancellation?

    /// Bumped when a new preview starts so in-flight background parses cannot mutate UI after dismiss.
    private var previewLoadGeneration: UInt64 = 0
    /// Cancellation for the parse owning `previewLoadGeneration`.
    private var previewCancellation: ParseCancellation?

    private struct PreviewLoad: Sendable {
        let generation: UInt64
        let cancellation: ParseCancellation
    }

    private func beginPreviewLoad(preservingArchiveSession: Bool = false) -> PreviewLoad {
        endPreviewLoad()
        teardownActiveViews(preservingArchiveSession: preservingArchiveSession)
        let load = PreviewLoad(generation: previewLoadGeneration, cancellation: ParseCancellation())
        previewCancellation = load.cancellation
        return load
    }

    private func teardownActiveViews(preservingArchiveSession: Bool) {
        animationTask?.cancel()
        animationTask = nil
        plateSwitchCancellation?.cancel()
        plateSwitchCancellation = nil
        if let recognizer = helpClickRecognizer {
            view.removeGestureRecognizer(recognizer)
            helpClickRecognizer = nil
        }
        helpView = nil
        helpBadgeButton = nil
        infoBadgeButton = nil
        scnView?.scene = nil
        scnView = nil
        hudView = nil
        plateImageView = nil
        plateLabel = nil
        show3DButton = nil
        toolpathModelNode = nil
        layerScrubber = nil
        axisGizmoNode = nil
        bedGridNode = nil
        if !preservingArchiveSession {
            archiveSession = nil
            state = PreviewContentState()
            view.subviews.forEach { $0.removeFromSuperview() }
        }
    }

    private func endPreviewLoad() {
        previewCancellation?.cancel()
        previewCancellation = nil
        previewLoadGeneration += 1
    }

    private func isPreviewLoadCurrent(_ generation: UInt64) -> Bool {
        generation == previewLoadGeneration
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        endPreviewLoad()
        // Release mesh/toolpath buffers and close the 3MF archive FD as soon as Quick Look closes.
        teardownActiveViews(preservingArchiveSession: false)
    }

    override convenience init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        self.init(userDefaults: .standard, nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    init(
        userDefaults: UserDefaults,
        nibName nibNameOrNil: NSNib.Name? = nil,
        bundle nibBundleOrNil: Bundle? = nil
    ) {
        self.userDefaults = userDefaults
        isHUDVisible = userDefaults.object(forKey: Self.showsInfoHUDDefaultsKey) as? Bool ?? false
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder: NSCoder) {
        userDefaults = .standard
        isHUDVisible = userDefaults.object(forKey: Self.showsInfoHUDDefaultsKey) as? Bool ?? false
        super.init(coder: coder)
    }

    var currentHUDView: HUDOverlay? {
        hudView
    }

    var currentHelpBadgeButton: NSButton? {
        helpBadgeButton
    }

    var currentHelpView: HelpOverlay? {
        helpView
    }

    var currentSceneView: ZoomSCNView? {
        scnView
    }

    var currentToolpath: ToolpathData? {
        state.loadedToolpath
    }

    var currentPlateImageView: NSImageView? {
        plateImageView
    }

    var currentPlateLabel: NSTextField? {
        plateLabel
    }

    var currentShow3DButton: Show3DButton? {
        show3DButton
    }

    override func loadView() {
        let v = KeyableView()
        v.keyDownHandler = { [weak self] event in
            self?.handleRootKeyDown(event: event) ?? false
        }
        self.view = v
    }

    /// Returns true if the event was handled. Used by both KeyableView (thumbnail mode)
    /// and ZoomSCNView (3D mode) so the same shortcuts work in both views.
    func handleRootKeyDown(event: NSEvent) -> Bool {
        let key = Int(event.keyCode)
        if key == 53, helpView != nil {
            toggleHelp()
            return true
        }
        if key == 123 {
            cyclePlate(-1); return true
        } // left arrow
        if key == 124 {
            cyclePlate(+1); return true
        } // right arrow
        if key == 126 {
            stepLayer(+1); return layerScrubber != nil
        } // up arrow
        if key == 125 {
            stepLayer(-1); return layerScrubber != nil
        } // down arrow
        if key == 36 || key == 76 { // Return / Keypad Enter
            if let button = show3DButton {
                show3DButtonTapped(button)
                return true
            }
        }

        guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return false }
        switch chars.lowercased() {
        case "?": toggleHelp(); return true
        case "i": toggleHUD(); return hudView != nil
        case "l":
            if layerScrubber != nil {
                toggleSingleLayerMode()
                return true
            }
            return false
        case "p":
            if layerScrubber != nil {
                toggleToolpathAnimation()
                return true
            }
            return false
        default: return false
        }
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        let interval = previewSignposts.beginInterval("Preview preparation", id: previewSignposts.makeSignpostID())
        prepareContent(at: url) { error in
            previewSignposts.endInterval("Preview preparation", interval)
            handler(error)
        }
    }

    private func prepareContent(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        let load = beginPreviewLoad(preservingArchiveSession: false)
        let loadGeneration = load.generation
        let cancellation = load.cancellation
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
        state.fileSizeBytes = fileSize
        let ext = url.pathExtension.lowercased()
        log.debug("preparePreviewOfFile ext=\(ext, privacy: .public) size=\(fileSize)")

        nonisolated(unsafe) let h = handler

        switch ext {
        case "3mf":
            let session = PreviewArchiveSession(url: url, cancellation: cancellation)
            archiveSession = session
            session.async { archive in
                let numbers = archive?.gcodePlateNumbers ?? []
                DispatchQueue.main.async {
                    guard self.isPreviewLoadCurrent(loadGeneration) else { return h(nil) }
                    guard !numbers.isEmpty else {
                        self.prepare3MFPreview(session: session, load: load, fileSize: fileSize, handler: h)
                        return
                    }
                    self.state.slicedPlates = numbers
                    self.loadSlicedPlate(at: 0, session: session, cancellation: cancellation) { error in
                        if error != nil, self.isPreviewLoadCurrent(loadGeneration) {
                            self.state.slicedPlates = []
                            self.prepare3MFPreview(
                                session: session,
                                load: load,
                                fileSize: fileSize,
                                preferImage: true,
                                handler: h
                            )
                        } else {
                            h(nil)
                        }
                    }
                }
            }
        case "stl":
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let mesh = try STLParser.parseMesh(from: url, limits: .quickLook, cancellation: cancellation)
                    let prepared = try Self.prepareMeshScene(
                        from: mesh,
                        plateIndex: 0,
                        fileSize: fileSize,
                        cancellation: cancellation
                    )
                    try cancellation.check()
                    DispatchQueue.main.async {
                        if self.isPreviewLoadCurrent(loadGeneration) {
                            self.showPreparedMeshScene(prepared)
                        }
                        h(nil)
                    }
                } catch {
                    log.error("STL parse failed: \(error.localizedDescription, privacy: .public)")
                    DispatchQueue.main.async {
                        h(
                            self.isPreviewLoadCurrent(loadGeneration)
                                ? PreviewError.meshLoadFailed(underlying: error)
                                : nil
                        )
                    }
                }
            }
        case "gcode":
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let toolpath = try GCodeParser.parse(
                        from: url,
                        limits: .quickLook,
                        cancellation: cancellation,
                        outputSegmentBudget: ResourceLimits.quickLook.previewGCodeSegments,
                        computesStatistics: true
                    )
                    let scene = ToolpathSceneBuilder.buildScene(from: toolpath)
                    let prepared = PreparedToolpathScene(toolpath: toolpath, scene: scene)
                    try cancellation.check()
                    DispatchQueue.main.async {
                        if self.isPreviewLoadCurrent(loadGeneration) {
                            self.showPreparedToolpathScene(prepared)
                        }
                        h(nil)
                    }
                } catch {
                    log.error("G-code parse failed: \(error.localizedDescription, privacy: .public)")
                    DispatchQueue.main.async {
                        h(
                            self.isPreviewLoadCurrent(loadGeneration)
                                ? PreviewError.meshLoadFailed(underlying: error)
                                : nil
                        )
                    }
                }
            }
        default:
            log.error("Unsupported preview format: \(ext, privacy: .public)")
            handler(PreviewError.unsupportedFormat)
        }
    }

    /// Computes submesh, per-plate normals, single-walk statistics, and `SCNScene` off the main thread.
    /// Computing normals on `displayMesh` rather than across all plates at once cuts normal calculation
    /// by up to N× on multi-plate 3MF archives and keeps per-plate vertex counts inside the parallel
    /// scratch budget.
    private nonisolated static func prepareMeshScene(
        from mesh: MeshData,
        plateIndex: Int,
        fileSize: Int64,
        bambuPlate: BambuPlateInfo? = nil,
        cancellation: ParseCancellation? = nil,
        normalProgress: ((Float) -> Void)? = nil
    ) throws -> PreparedMeshScene {
        var displayMesh = mesh.plates.count > 1 ? mesh.submesh(plateIndex: plateIndex) : mesh
        if mesh.plates.count > 1, displayMesh.indices.isEmpty {
            if let fallbackIndex = (0 ..< mesh.plates.count).first(where: {
                !mesh.submesh(plateIndex: $0).indices.isEmpty
            }) {
                displayMesh = mesh.submesh(plateIndex: fallbackIndex)
            } else {
                displayMesh = mesh
            }
        }
        if displayMesh.normals == nil {
            try displayMesh.computeNormals(progress: normalProgress, cancellation: cancellation)
        }
        let stats = displayMesh.statistics()
        let scene = SceneBuilder.buildScene(
            from: displayMesh,
            precomputedBounds: stats.boundingBox,
            cancellation: cancellation
        )
        try cancellation?.check()
        let hud = HUDStats(
            triangleCount: displayMesh.indices.count / 3,
            vertexCount: displayMesh.vertices.count,
            dimensionsMM: stats.boundingBox.dimensions,
            volumeMM3: stats.volume,
            fileSize: fileSize,
            metadata: displayMesh.metadata,
            bambuPlate: bambuPlate,
            materials: displayMesh.materials
        )
        return PreparedMeshScene(
            fullMesh: mesh,
            displayBounds: stats.boundingBox,
            scene: scene,
            stats: hud
        )
    }

    private func loadSlicedPlate(
        at index: Int,
        session: PreviewArchiveSession,
        cancellation: ParseCancellation,
        completion: @escaping @MainActor (Error?) -> Void
    ) {
        let number = state.slicedPlates[index]
        let mode = state.toolpathColorMode
        let generation = previewLoadGeneration
        session.async { archive in
            do {
                try cancellation.check()
                guard let archive else { throw ThreeMFMeshParserError.cannotOpenArchive }
                let data = try archive.parsePlateToolpath(
                    number,
                    limits: .quickLook,
                    cancellation: cancellation,
                    outputSegmentBudget: ResourceLimits.quickLook.previewGCodeSegments,
                    computesStatistics: true
                )
                try cancellation.check()
                let prepared = PreparedToolpathScene(
                    toolpath: data, scene: ToolpathSceneBuilder.buildScene(from: data, colorMode: mode)
                )
                DispatchQueue.main.async {
                    guard self.isPreviewLoadCurrent(generation), !cancellation.isCancelled else {
                        return completion(nil)
                    }
                    self.teardownActiveViews(preservingArchiveSession: true)
                    self.view.subviews.forEach { $0.removeFromSuperview() }
                    self.state.currentPlateIndex = index
                    self.state.requestedSliceIndex = nil
                    self.state.toolpathColorMode = mode
                    self.showPreparedToolpathScene(prepared)
                    if self.state.slicedPlates.count > 1 { self.showPlateLabel() }
                    self.requestPlateInfoIfNeeded()
                    completion(nil)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(self.isPreviewLoadCurrent(generation) && !cancellation.isCancelled ? error : nil)
                }
            }
        }
    }

    /// Renders a prepared G-code toolpath scene in the `ZoomSCNView`.
    private func showPreparedToolpathScene(_ prepared: PreparedToolpathScene) {
        let toolpath = prepared.toolpath
        let scene = prepared.scene
        log.debug("showToolpathScene segments=\(toolpath.segments.count) layers=\(toolpath.layerCount)")
        state.loadedToolpath = toolpath
        state.activeMeshBounds = toolpath.boundingBox
        state.defaultCameraPosition = scene.rootNode.childNode(withName: "camera", recursively: true)?.position

        let scnView = makeConfiguredSceneView(scene: scene)
        self.scnView = scnView
        toolpathModelNode = scene.rootNode.childNode(withName: "toolpath", recursively: false)

        installOverlayChrome { hud in
            hud.update(toolpathStats: makeToolpathStats(for: toolpath))
        }

        if toolpath.layerCount > 1 {
            let scrubber = LayerScrubber(layerCount: toolpath.layerCount)
            scrubber.translatesAutoresizingMaskIntoConstraints = false
            scrubber.singleLayerOnly = state.singleLayerOnly
            scrubber.setLayer(toolpath.layerCount - 1)
            scrubber.onChange = { [weak self] layer in
                self?.applyVisibleToolpathLayer(layer)
            }
            scrubber.onToggleSingleLayer = { [weak self] in
                self?.toggleSingleLayerMode()
            }
            view.addSubview(scrubber)
            NSLayoutConstraint.activate([
                scrubber.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                scrubber.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
                scrubber.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            ])
            layerScrubber = scrubber
            if state.singleLayerOnly {
                applyVisibleToolpathLayer(scrubber.currentLayer)
            }
        }

        DispatchQueue.main.async { [weak scnView] in
            scnView?.window?.makeFirstResponder(scnView)
        }
    }

    private func applyVisibleToolpathLayer(_ layer: Int) {
        guard let node = toolpathModelNode else { return }
        let clamped = max(0, layer)
        if state.singleLayerOnly {
            ToolpathSceneBuilder.setVisibleLayers(range: clamped ... clamped, on: node)
        } else {
            ToolpathSceneBuilder.setVisibleLayers(through: clamped, on: node)
        }
    }

    private func toggleSingleLayerMode() {
        guard let scrubber = layerScrubber else { return }
        state.singleLayerOnly.toggle()
        scrubber.singleLayerOnly = state.singleLayerOnly
        applyVisibleToolpathLayer(scrubber.currentLayer)
    }

    /// Cycles the toolpath color mode (`c` key). Rebuilds per-layer geometries once.
    private func cycleToolpathColorMode() {
        guard let toolpath = state.loadedToolpath, let node = toolpathModelNode else { return }
        let order: [ToolpathSceneBuilder.ColorMode] = [
            .layerRainbow, .travelVsExtrusion, .feedrate, .uniform, .feature, .filament,
        ]
        let nextIndex = (order.firstIndex(of: state.toolpathColorMode) ?? 0) + 1
        state.toolpathColorMode = order[nextIndex % order.count]
        ToolpathSceneBuilder.applyColorMode(state.toolpathColorMode, to: node, toolpath: toolpath)
        if let hud = hudView {
            hud.update(toolpathStats: makeToolpathStats(for: toolpath))
        }
    }

    private func makeToolpathStats(for toolpath: ToolpathData) -> ToolpathHUDStats {
        let modeLabel = switch state.toolpathColorMode {
        case .layerRainbow: String(localized: "Layer rainbow")
        case .travelVsExtrusion: String(localized: "Travel vs extrusion")
        case .feedrate: String(localized: "Feedrate heatmap")
        case .uniform: String(localized: "Uniform")
        case .feature: String(localized: "Feature")
        case .filament: String(localized: "Filament")
        }
        return ToolpathHUDStats(
            segmentCount: toolpath.totalSegmentCount,
            layerCount: toolpath.layerCount,
            totalExtrudedMM: toolpath.totalExtrudedMM,
            totalTravelMM: toolpath.totalTravelMM,
            estimatedSeconds: toolpath.estimatedSeconds,
            dimensionsMM: toolpath.boundingBox.dimensions,
            fileSize: state.fileSizeBytes,
            colorMode: modeLabel,
            bambuPlate: state.plateInfoByNumber[currentPlateNumber]
        )
    }

    /// Steps the layer scrubber by `delta`. No-op if no scrubber is present.
    private func stepLayer(_ delta: Int) {
        guard let scrubber = layerScrubber else { return }
        let next = scrubber.currentLayer + delta
        scrubber.setLayer(next)
        applyVisibleToolpathLayer(scrubber.currentLayer)
    }

    private func toggleToolpathAnimation() {
        if let task = animationTask {
            task.cancel()
            animationTask = nil
            return
        }
        guard let scrubber = layerScrubber, let toolpath = state.loadedToolpath else { return }
        let total = toolpath.layerCount
        guard total > 1 else { return }
        scrubber.setLayer(0)
        applyVisibleToolpathLayer(0)
        let stepSize = max(1, total / 90)

        animationTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled,
                  let scrubber = self.layerScrubber,
                  scrubber.currentLayer < total - 1
            {
                try? await Task.sleep(nanoseconds: 33_000_000) // ~30 fps
                if Task.isCancelled {
                    break
                }
                let next = min(total - 1, scrubber.currentLayer + stepSize)
                scrubber.setLayer(next)
                self.applyVisibleToolpathLayer(next)
            }
            self?.animationTask = nil
        }
    }

    private func prepare3MFPreview(
        session: PreviewArchiveSession,
        load: PreviewLoad,
        fileSize: Int64,
        preferImage: Bool = false,
        handler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let h = handler
        let loadGeneration = load.generation

        if !preferImage, fileSize > 0, fileSize < Self.autoLoad3DSizeThreshold {
            load3MFScene(session: session, load: load, fileSize: fileSize, handler: handler)
            return
        }

        let maxPx = targetPreviewMaxPixelSize()
        session.async { [weak self] archive in
            var plates: [ThreeMFExtractor.PlateThumbnail] = []
            var image: CGImage?
            if let archive {
                plates = ThreeMFExtractor.listPlates(from: archive)
                if let first = plates.first,
                   let data = try? ThreeMFExtractor.extractPlate(first, from: archive, cacheOnDisk: false)
                {
                    image = SafePNGValidator.cgImage(fromPNG: data, maxPixelSize: maxPx)
                }
                if image == nil, let data = try? ThreeMFExtractor.extractThumbnail(from: archive) {
                    image = SafePNGValidator.cgImage(fromPNG: data, maxPixelSize: maxPx)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPreviewLoadCurrent(loadGeneration) else {
                    h(nil)
                    return
                }
                guard let image else {
                    self.load3MFScene(session: session, load: load, fileSize: fileSize, handler: h)
                    return
                }
                self.state.plates = plates
                self.state.currentPlateIndex = 0

                let nsImage = NSImage(cgImage: image, size: .zero)
                self.cachePlateImage(nsImage, at: 0)
                self.showImage(nsImage)

                self.installOverlayChrome { hud in
                    hud.updatePlatePreview(
                        fileSize: fileSize,
                        plateNumber: self.currentPlateNumber,
                        plateCount: max(1, plates.count),
                        bambuPlate: nil
                    )
                }
                if self.isHUDVisible {
                    self.requestPlateInfoIfNeeded()
                }

                if plates.count > 1 {
                    self.showPlateLabel()
                }
                self.showShow3DButton()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.view.window?.makeFirstResponder(self.view)
                }
                h(nil)
            }
        }
    }

    private func load3MFScene(
        session: PreviewArchiveSession,
        load: PreviewLoad,
        fileSize: Int64,
        handler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let h = handler
        let loadGeneration = load.generation
        let cancellation = load.cancellation
        let shouldExtractPlateInfo = isHUDVisible
        session.async { archive in
            do {
                guard let archive else { throw ThreeMFMeshParserError.cannotOpenArchive }
                let mesh = try ThreeMFMeshParser.parseMesh(
                    from: archive,
                    limits: .quickLook,
                    cancellation: cancellation,
                    computesNormals: false
                )
                let plateNum = mesh.plates.first?.id ?? 1
                let plateInfo = shouldExtractPlateInfo
                    ? ThreeMFExtractor.extractPlateInfo(plateIndex: plateNum, from: archive, cancellation: cancellation)
                    : nil
                let prepared = try Self.prepareMeshScene(
                    from: mesh,
                    plateIndex: 0,
                    fileSize: fileSize,
                    bambuPlate: plateInfo,
                    cancellation: cancellation
                )
                try cancellation.check()
                DispatchQueue.main.async {
                    if self.isPreviewLoadCurrent(loadGeneration) {
                        if let plateInfo {
                            self.state.plateInfoByNumber[plateNum] = plateInfo
                            self.state.plateInfoRequested.insert(plateNum)
                        }
                        self.showPreparedMeshScene(prepared)
                    }
                    h(nil)
                }
            } catch {
                log.error("3MF mesh parse failed: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    h(
                        self.isPreviewLoadCurrent(loadGeneration)
                            ? PreviewError.meshLoadFailed(underlying: error)
                            : nil
                    )
                }
            }
        }
    }

    // MARK: - Plate cycling

    private func showPlateLabel() {
        let prev = makePlateChevron(
            symbol: "‹",
            action: #selector(plateChevronPrev),
            accessibilityLabel: String(localized: "Previous plate")
        )
        let next = makePlateChevron(
            symbol: "›",
            action: #selector(plateChevronNext),
            accessibilityLabel: String(localized: "Next plate")
        )

        let label = NSTextField(labelWithString: plateLabelText())
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [prev, label, next])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let pill = NSVisualEffectView()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            pill.material = .windowBackground
            pill.blendingMode = .behindWindow
        } else {
            pill.material = .hudWindow
            pill.blendingMode = .withinWindow
        }
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 6
        pill.layer?.masksToBounds = true
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(stack)
        view.addSubview(pill)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),

            pill.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            pill.bottomAnchor.constraint(equalTo: layerScrubber?.topAnchor ?? view.bottomAnchor, constant: -10),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -110),
        ])
        plateLabel = label
    }

    private func makePlateChevron(symbol: String, action: Selector, accessibilityLabel: String) -> NSButton {
        let button = NSButton()
        button.title = symbol
        button.isBordered = false
        button.bezelStyle = .accessoryBarAction
        button.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = action
        button.setButtonType(.momentaryChange)
        button.toolTip = accessibilityLabel
        button.setAccessibilityLabel(accessibilityLabel)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    @objc private func plateChevronPrev() {
        cyclePlate(-1)
    }

    @objc private func plateChevronNext() {
        cyclePlate(+1)
    }

    private func plateLabelText() -> String {
        if let number = state.slicedPlates[safe: state.currentPlateIndex] {
            return String(format: String(localized: "Plate %d"), number)
        }
        if scnView != nil, state.meshPlates.count > 1 {
            let base = String(
                format: String(localized: "Plate %d / %d"),
                state.currentPlateIndex + 1, state.meshPlates.count
            )
            let rawName = state.meshPlates[safe: state.currentPlateIndex]?.name ?? ""
            let name = UntrustedTextSanitizer.singleLine(rawName, maxScalars: 120)
            return name.isEmpty ? base : "\(base) · \(name)"
        }
        let n = state.plates.count
        let i = state.currentPlateIndex + 1
        if currentPlateNumber != i {
            return String(format: String(localized: "Plate %d"), currentPlateNumber)
        }
        return String(
            format: String(localized: "Plate %d / %d"),
            i, n
        )
    }

    private func cyclePlate(_ direction: Int) {
        if state.slicedPlates.count > 1, let session = archiveSession {
            let count = state.slicedPlates.count
            let next = ((state.requestedSliceIndex ?? state.currentPlateIndex) + direction + count) % count
            state.requestedSliceIndex = next
            plateSwitchCancellation?.cancel()
            let token = ParseCancellation()
            plateSwitchCancellation = token
            loadSlicedPlate(at: next, session: session, cancellation: token) { [weak self] error in
                guard let self, error != nil else { return }
                self.plateLabel?.stringValue = self.plateLabelText() + " · " + String(localized: "Switch failed")
            }
            return
        }
        if scnView != nil, state.meshPlates.count > 1 {
            state.currentPlateIndex = (state.currentPlateIndex + direction + state.meshPlates.count)
                % state.meshPlates.count
            rebuildPlateScene()
            plateLabel?.stringValue = plateLabelText()
            return
        }
        guard state.plates.count > 1, let session = archiveSession else { return }
        let next = (state.currentPlateIndex + direction + state.plates.count) % state.plates.count
        state.currentPlateIndex = next
        plateLabel?.stringValue = plateLabelText()
        let plate = state.plates[next]
        let plateNum = plate.index ?? (next + 1)
        hudView?.updatePlatePreview(
            fileSize: state.fileSizeBytes,
            plateNumber: plateNum,
            plateCount: state.plates.count,
            bambuPlate: state.plateInfoByNumber[plateNum]
        )
        if isHUDVisible {
            requestPlateInfo(plateNumber: plateNum)
        }

        if let cached = state.plateImagesByIndex[next] {
            plateImageView?.image = cached
            return
        }

        let maxPx = targetPreviewMaxPixelSize()
        session.async { archive in
            guard let archive,
                  let data = try? ThreeMFExtractor.extractPlate(plate, from: archive, cacheOnDisk: false),
                  let image = SafePNGValidator.cgImage(fromPNG: data, maxPixelSize: maxPx)
            else { return }
            let nsImage = NSImage(cgImage: image, size: .zero)
            DispatchQueue.main.async {
                guard self.archiveSession === session,
                      self.scnView == nil,
                      self.state.plates[safe: self.state.currentPlateIndex] == plate
                else { return }
                self.cachePlateImage(nsImage, at: next)
                self.plateImageView?.image = nsImage
            }
        }
    }

    // MARK: - "Show 3D" button

    private func showShow3DButton() {
        let button = Show3DButton()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.target = self
        button.action = #selector(show3DButtonTapped)
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            button.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        show3DButton = button
    }

    @objc private func show3DButtonTapped(_ sender: NSView) {
        guard let session = archiveSession else { return }
        let selectedPlateIndex = state.currentPlateIndex
        let fileSize = state.fileSizeBytes
        let existingPlateInfos = state.plateInfoByNumber

        endPreviewLoad()
        let load = PreviewLoad(generation: previewLoadGeneration, cancellation: ParseCancellation())
        previewCancellation = load.cancellation
        let loadGeneration = load.generation
        let cancellation = load.cancellation
        let shouldExtractPlateInfo = isHUDVisible

        show3DButton = nil
        sender.removeFromSuperview()
        let overlay = LoadingOverlay()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])

        session.async { archive in
            let progressCallback: (Float) -> Void = { fraction in
                DispatchQueue.main.async {
                    guard self.isPreviewLoadCurrent(loadGeneration) else { return }
                    overlay.progress = Double(fraction)
                }
            }
            do {
                guard let archive else { throw ThreeMFMeshParserError.cannotOpenArchive }
                let mesh = try ThreeMFMeshParser.parseMesh(
                    from: archive,
                    limits: .quickLook,
                    cancellation: cancellation,
                    computesNormals: false,
                    progress: { frac in progressCallback(0.85 * frac) }
                )
                let initialIdx = mesh.plates.indices.contains(selectedPlateIndex) ? selectedPlateIndex : 0
                let plateNum = mesh.plates[safe: initialIdx]?.id ?? (initialIdx + 1)
                var plateInfo = existingPlateInfos[plateNum]
                var didExtractPlateInfo = false
                if plateInfo == nil, shouldExtractPlateInfo {
                    plateInfo = ThreeMFExtractor.extractPlateInfo(
                        plateIndex: plateNum,
                        from: archive,
                        cancellation: load.cancellation
                    )
                    didExtractPlateInfo = plateInfo != nil
                }
                let prepared = try Self.prepareMeshScene(
                    from: mesh,
                    plateIndex: initialIdx,
                    fileSize: fileSize,
                    bambuPlate: plateInfo,
                    cancellation: cancellation,
                    normalProgress: { frac in progressCallback(0.85 + 0.15 * frac) }
                )
                try cancellation.check()
                DispatchQueue.main.async {
                    guard self.isPreviewLoadCurrent(loadGeneration) else { return }
                    self.view.subviews.forEach { $0.removeFromSuperview() }
                    self.plateImageView = nil
                    self.plateLabel = nil
                    self.hudView = nil
                    self.helpBadgeButton = nil
                    self.infoBadgeButton = nil
                    if let plateInfo {
                        self.state.plateInfoByNumber[plateNum] = plateInfo
                    }
                    if didExtractPlateInfo {
                        self.state.plateInfoRequested.insert(plateNum)
                    }
                    self.showPreparedMeshScene(prepared, initialPlateIndex: initialIdx)
                }
            } catch {
                log.error("3MF Show3D parse failed: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    guard self.isPreviewLoadCurrent(loadGeneration) else { return }
                    self.replaceOverlayWithError(overlay: overlay, error: error)
                }
            }
        }
    }

    private func replaceOverlayWithError(overlay: NSView, error: Error) {
        overlay.removeFromSuperview()
        let container = NSVisualEffectView()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            container.material = .windowBackground
            container.blendingMode = .behindWindow
        } else {
            container.material = .hudWindow
            container.blendingMode = .withinWindow
        }
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 6
        container.translatesAutoresizingMaskIntoConstraints = false

        let detail = UntrustedTextSanitizer.singleLine(error.localizedDescription, maxScalars: 120)
        let label = NSTextField(labelWithString: String(
            format: String(localized: "Failed to load 3D — %@"),
            detail
        ))
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        view.addSubview(container)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            container.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 10),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
    }

    // MARK: - View builders

    private func makeConfiguredSceneView(scene: SCNScene) -> ZoomSCNView {
        let scnView = ZoomSCNView()
        scnView.scene = scene
        scnView.allowsCameraControl = true
        scnView.autoenablesDefaultLighting = false
        scnView.backgroundColor = .windowBackgroundColor
        scnView.antialiasingMode = .multisampling2X
        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.translatesAutoresizingMaskIntoConstraints = false
        scnView.keyDownHandler = { [weak self] event in
            self?.handleSceneKeyDown(event: event) ?? false
        }
        view.addSubview(scnView)
        NSLayoutConstraint.activate([
            scnView.topAnchor.constraint(equalTo: view.topAnchor),
            scnView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scnView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scnView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        return scnView
    }

    private func installOverlayChrome(configureHUD: (HUDOverlay) -> Void) {
        let help = NSButton()
        help.title = "?"
        help.bezelStyle = .circular
        help.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        help.target = self
        help.action = #selector(helpBadgeTapped)
        help.translatesAutoresizingMaskIntoConstraints = false
        help.toolTip = String(localized: "Keyboard shortcuts")
        help.setAccessibilityLabel(String(localized: "Keyboard shortcuts"))
        view.addSubview(help)
        helpBadgeButton = help

        let info = NSButton()
        info.title = "i"
        info.bezelStyle = .circular
        info.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        info.target = self
        info.action = #selector(infoBadgeTapped)
        info.translatesAutoresizingMaskIntoConstraints = false
        info.toolTip = String(localized: "Show info")
        info.setAccessibilityLabel(String(localized: "Show info"))
        view.addSubview(info)
        infoBadgeButton = info

        let hud = HUDOverlay()
        hud.translatesAutoresizingMaskIntoConstraints = false
        hud.onClose = { [weak self] in self?.toggleHUD() }
        configureHUD(hud)
        view.addSubview(hud)
        hudView = hud

        NSLayoutConstraint.activate([
            help.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            help.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            help.widthAnchor.constraint(equalToConstant: 22),
            help.heightAnchor.constraint(equalToConstant: 22),

            info.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            info.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            info.widthAnchor.constraint(equalToConstant: 22),
            info.heightAnchor.constraint(equalToConstant: 22),

            hud.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            hud.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            hud.trailingAnchor.constraint(lessThanOrEqualTo: help.leadingAnchor, constant: -8),
            hud.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -46),
        ])

        applyHUDVisibility(animated: false)
    }

    @objc private func infoBadgeTapped() {
        toggleHUD()
    }

    private func targetPreviewMaxPixelSize() -> Int {
        let scale = view.window?.backingScaleFactor ?? view.window?.screen?.backingScaleFactor ?? 2.0
        let w = view.bounds.width
        let h = view.bounds.height
        let raw = max(w, h) * scale
        let fallback: CGFloat = w < 1 || h < 1 ? 2560 : raw
        return Int(min(4096, max(512, fallback.rounded())))
    }

    private func cachePlateImage(_ image: NSImage, at index: Int) {
        state.plateImagesByIndex[index] = image
        while state.plateImagesByIndex.count > 16 {
            guard let key = state.plateImagesByIndex.keys.first else { break }
            state.plateImagesByIndex.removeValue(forKey: key)
        }
    }

    private func cachePreparedScene(_ prepared: PreparedMeshScene, at index: Int) {
        state.preparedPlateScenes[index] = prepared
        while state.preparedPlateScenes.count > 4 {
            guard let key = state.preparedPlateScenes.keys.first else { break }
            state.preparedPlateScenes.removeValue(forKey: key)
        }
    }

    private func requestPlateInfoIfNeeded() {
        guard isHUDVisible else { return }
        requestPlateInfo(plateNumber: currentPlateNumber)
    }

    private func showPreparedMeshScene(_ prepared: PreparedMeshScene, initialPlateIndex: Int = 0) {
        let mesh = prepared.fullMesh
        log.debug("show3DScene vertices=\(mesh.vertices.count) tris=\(mesh.indices.count / 3)")
        state.loadedMesh = mesh
        state.meshPlates = mesh.plates
        state.currentPlateIndex = initialPlateIndex
        state.activeMeshBounds = prepared.displayBounds
        state.defaultCameraPosition = prepared.scene.rootNode
            .childNode(withName: "camera", recursively: true)?.position

        let scnView = makeConfiguredSceneView(scene: prepared.scene)
        self.scnView = scnView

        cachePreparedScene(prepared, at: initialPlateIndex)
        installOverlayChrome { hud in
            state.hudStats = prepared.stats
            hud.update(stats: prepared.stats)
        }
        requestPlateInfoIfNeeded()

        if state.meshPlates.count > 1 {
            showPlateLabel()
        }

        DispatchQueue.main.async { [weak scnView] in
            scnView?.window?.makeFirstResponder(scnView)
        }
    }

    /// Rebuilds the active 3D scene to show `currentPlateIndex`'s geometry, preserving
    /// bed-grid and axis-gizmo toggle states across plates.
    private func rebuildPlateScene() {
        guard let mesh = state.loadedMesh, let scnView, state.meshPlates.count > 1 else { return }
        let plateIndex = state.currentPlateIndex
        if let prepared = state.preparedPlateScenes[plateIndex] {
            applyPreparedPlateScene(prepared, to: scnView)
            requestPlateInfoIfNeeded()
            return
        }

        plateSwitchCancellation?.cancel()
        let cancellation = ParseCancellation()
        plateSwitchCancellation = cancellation
        plateSwitchGeneration += 1
        let generation = plateSwitchGeneration
        let fileSize = state.fileSizeBytes
        let bambuPlate = state.plateInfoByNumber[currentPlateNumber]

        DispatchQueue.global(qos: .userInitiated).async {
            guard let prepared = try? Self.prepareMeshScene(
                from: mesh,
                plateIndex: plateIndex,
                fileSize: fileSize,
                bambuPlate: bambuPlate,
                cancellation: cancellation
            ) else { return }
            DispatchQueue.main.async {
                guard self.plateSwitchGeneration == generation,
                      self.state.currentPlateIndex == plateIndex,
                      let scnView = self.scnView
                else { return }
                self.cachePreparedScene(prepared, at: plateIndex)
                self.applyPreparedPlateScene(prepared, to: scnView)
                self.requestPlateInfoIfNeeded()
            }
        }
    }

    private func applyPreparedPlateScene(_ prepared: PreparedMeshScene, to scnView: ZoomSCNView) {
        state.activeMeshBounds = prepared.displayBounds
        state.defaultCameraPosition = prepared.scene.rootNode
            .childNode(withName: "camera", recursively: true)?.position
        scnView.scene = prepared.scene
        if let cam = prepared.scene.rootNode.childNode(withName: "camera", recursively: true) {
            scnView.pointOfView = cam
        }
        axisGizmoNode = nil
        bedGridNode = nil
        if state.showsAxisGizmo {
            attachAxisGizmo()
        }
        if state.showsBedGrid {
            attachBedGrid()
        }
        state.hudStats = prepared.stats
        hudView?.update(stats: prepared.stats)
    }

    private func showImage(_ image: NSImage) {
        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        plateImageView = imageView
    }

    // MARK: - HUD

    private var currentPlateNumber: Int {
        state.slicedPlates[safe: state.currentPlateIndex]
            ?? state.meshPlates[safe: state.currentPlateIndex]?.id
            ?? state.plates[safe: state.currentPlateIndex]?.index
            ?? 1
    }

    private func requestPlateInfo(plateNumber: Int) {
        guard let session = archiveSession, state.plateInfoRequested.insert(plateNumber).inserted else { return }
        let cancellation = previewCancellation
        session.async { [weak self] archive in
            guard let archive else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.archiveSession === session else { return }
                    self.state.plateInfoRequested.remove(plateNumber)
                }
                return
            }
            let info = ThreeMFExtractor.extractPlateInfo(
                plateIndex: plateNumber,
                from: archive,
                cancellation: cancellation
            )
            guard let info else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.archiveSession === session else { return }
                self.state.plateInfoByNumber[plateNumber] = info
                guard self.currentPlateNumber == plateNumber else { return }
                if let toolpath = self.state.loadedToolpath {
                    self.hudView?.update(toolpathStats: self.makeToolpathStats(for: toolpath))
                } else if let stats = self.state.hudStats {
                    let merged = HUDStats(
                        triangleCount: stats.triangleCount,
                        vertexCount: stats.vertexCount,
                        dimensionsMM: stats.dimensionsMM,
                        volumeMM3: stats.volumeMM3,
                        fileSize: stats.fileSize,
                        metadata: stats.metadata,
                        bambuPlate: info,
                        materials: stats.materials
                    )
                    self.state.hudStats = merged
                    self.hudView?.update(stats: merged)
                } else if self.scnView == nil {
                    self.hudView?.updatePlatePreview(
                        fileSize: self.state.fileSizeBytes,
                        plateNumber: plateNumber,
                        plateCount: max(1, self.state.plates.count),
                        bambuPlate: info
                    )
                }
            }
        }
    }

    private func showMakerWorldListing(in hud: HUDOverlay) {
        guard let session = archiveSession else { return }
        if let mesh = state.loadedMesh {
            hud.listing = mesh.metadata.flatMap(MakerWorldListing.init)
            return
        }

        // Thumbnail and sliced previews share one root model across all plates.
        hud.listing = state.listing
        guard !state.listingRequested else { return }
        state.listingRequested = true
        let cancellation = previewCancellation
        session.async { [weak self] archive in
            guard let archive else { return }
            let metadata = try? ThreeMFMeshParser.parseMetadata(
                from: archive, limits: .quickLook, cancellation: cancellation
            )
            let listing = metadata.flatMap(MakerWorldListing.init)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.archiveSession === session, self.state.loadedMesh == nil else { return }
                self.state.listing = listing
                self.hudView?.listing = listing
            }
        }
    }

    private func applyHUDVisibility(animated: Bool) {
        guard let hud = hudView else { return }
        hudAnimationGeneration += 1
        let gen = hudAnimationGeneration

        infoBadgeButton?.isHidden = isHUDVisible
        hud.isAcceptingHits = isHUDVisible

        if isHUDVisible {
            hud.isHidden = false
            hud.flushPendingStats()
            requestPlateInfoIfNeeded()
            showMakerWorldListing(in: hud)
        }

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !shouldAnimate {
            hud.isHidden = !isHUDVisible
            hud.alphaValue = isHUDVisible ? 1 : 0
            return
        }

        if isHUDVisible {
            hud.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                hud.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                hud.animator().alphaValue = 0
            } completionHandler: { [weak self, weak hud] in
                Task { @MainActor [weak self, weak hud] in
                    guard let self, self.hudAnimationGeneration == gen, !self.isHUDVisible else { return }
                    hud?.isHidden = true
                }
            }
        }
    }

    private func toggleHUD() {
        guard hudView != nil else { return }
        isHUDVisible.toggle()
        userDefaults.set(isHUDVisible, forKey: Self.showsInfoHUDDefaultsKey)
        applyHUDVisibility(animated: true)
    }

    // MARK: - Key handling (called from ZoomSCNView)

    func handleSceneKeyDown(event: NSEvent) -> Bool {
        if handleRootKeyDown(event: event) {
            return true
        }

        guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return false }
        let c = chars.lowercased()
        switch c {
        case "r", "0": resetCamera(); return true
        case "o": toggleOrthographic(); return true
        case "w": toggleWireframe(); return true
        case "g": toggleBedGrid(); return true
        case "a": toggleAxisGizmo(); return true
        case "c":
            if state.loadedToolpath != nil {
                cycleToolpathColorMode()
                return true
            }
            return false
        case "1": setCameraPreset(.top); return true
        case "2": setCameraPreset(.bottom); return true
        case "3": setCameraPreset(.front); return true
        case "4": setCameraPreset(.back); return true
        case "5": setCameraPreset(.left); return true
        case "6": setCameraPreset(.right); return true
        default: return false
        }
    }

    // MARK: - Wireframe toggle

    private func toggleWireframe() {
        guard state.loadedToolpath == nil,
              let scene = scnView?.scene,
              let modelNode = scene.rootNode.childNode(withName: "model", recursively: false),
              let geometry = modelNode.geometry
        else { return }
        let current = geometry.materials.first?.fillMode ?? .fill
        let next: SCNFillMode = (current == .fill) ? .lines : .fill
        for material in geometry.materials {
            material.fillMode = next
            material.lightingModel = (next == .lines) ? .constant : .phong
        }
        log.debug("wireframe toggled")
    }

    // MARK: - Camera presets, reset, & orthographic toggle

    private enum CameraPreset {
        case top, bottom, front, back, left, right
    }

    private func currentWorldHalfExtents() -> simd_float3 {
        if let bbox = state.activeMeshBounds {
            let dims = bbox.max - bbox.min
            let maxDim = max(dims.x, max(dims.y, dims.z))
            guard maxDim.isFinite, maxDim >= 1e-6 else { return simd_float3(1, 1, 1) }
            let scale: Float = 2.0 / maxDim
            return simd_float3(dims.x, dims.z, dims.y) * (0.5 * scale)
        }
        return simd_float3(1, 1, 1)
    }

    private func resetCamera() {
        guard let scnView, let cameraNode = scnView.pointOfView else { return }
        let position = state.defaultCameraPosition ?? SceneBuilder.fittedCameraPosition(
            halfExtents: currentWorldHalfExtents(),
            direction: simd_float3(-2.5, 1.5, 4),
            fovDegrees: 45,
            fill: 0.9
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        SCNTransaction.begin()
        SCNTransaction.animationDuration = reduceMotion ? 0 : 0.35
        cameraNode.camera?.usesOrthographicProjection = false
        cameraNode.camera?.fieldOfView = 45
        cameraNode.position = position
        cameraNode.look(at: SCNVector3(0, 0, 0))
        SCNTransaction.commit()
    }

    private func toggleOrthographic() {
        guard let cameraNode = scnView?.pointOfView, let camera = cameraNode.camera else { return }
        let nextOrtho = !camera.usesOrthographicProjection
        if nextOrtho {
            let dist = max(0.25, Double(simd_length(cameraNode.simdWorldPosition)))
            let halfFOV = Double(camera.fieldOfView) * .pi / 360.0
            let matchedScale = dist * tan(halfFOV)
            if matchedScale.isFinite {
                camera.orthographicScale = min(
                    max(matchedScale, ZoomSCNView.minOrthoScale),
                    ZoomSCNView.maxOrthoScale
                )
            }
        }
        camera.usesOrthographicProjection = nextOrtho
    }

    private func setCameraPreset(_ preset: CameraPreset) {
        guard let scnView, let cameraNode = scnView.pointOfView else { return }
        let halfExtents = currentWorldHalfExtents()
        let direction = switch preset {
        case .top: simd_float3(0, 1, 0.001)
        case .bottom: simd_float3(0, -1, 0.001)
        case .front: simd_float3(0, 0, 1)
        case .back: simd_float3(0, 0, -1)
        case .left: simd_float3(-1, 0, 0)
        case .right: simd_float3(1, 0, 0)
        }
        let position = SceneBuilder.fittedCameraPosition(
            halfExtents: halfExtents,
            direction: direction,
            fovDegrees: 45,
            fill: 0.9
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        SCNTransaction.begin()
        SCNTransaction.animationDuration = reduceMotion ? 0 : 0.4
        if cameraNode.camera?.usesOrthographicProjection == false {
            cameraNode.camera?.fieldOfView = 45
        }
        cameraNode.position = position
        cameraNode.look(at: SCNVector3(0, 0, 0))
        SCNTransaction.commit()
        log.debug("camera preset \(String(describing: preset), privacy: .public)")
    }

    // MARK: - Toggleable scene helpers and help overlay

    @objc private func helpBadgeTapped() {
        toggleHelp()
    }

    private func toggleHelp() {
        if let existing = helpView {
            existing.removeFromSuperview()
            helpView = nil
            if let recognizer = helpClickRecognizer {
                view.removeGestureRecognizer(recognizer)
                helpClickRecognizer = nil
            }
            return
        }
        let help = HelpOverlay()
        help.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(help)
        let centerX = help.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        let centerY = help.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        centerX.priority = .defaultHigh
        centerY.priority = .defaultHigh
        NSLayoutConstraint.activate([
            centerX,
            centerY,
            help.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 10),
            help.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -10),
            help.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 10),
            help.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -10),
        ])
        let click = NSClickGestureRecognizer(target: self, action: #selector(dismissHelpIfOutside(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        help.addGestureRecognizer(NSClickGestureRecognizer())
        view.addGestureRecognizer(click)
        helpClickRecognizer = click
        helpView = help
    }

    @objc private func dismissHelpIfOutside(_ recognizer: NSClickGestureRecognizer) {
        guard let help = helpView else { return }
        let pointInView = recognizer.location(in: view)
        if let badge = helpBadgeButton {
            let pointInBadge = badge.convert(pointInView, from: view)
            if badge.bounds.contains(pointInBadge) {
                return
            }
        }
        let point = recognizer.location(in: help)
        if !help.bounds.contains(point) {
            help.removeFromSuperview()
            helpView = nil
            view.removeGestureRecognizer(recognizer)
            helpClickRecognizer = nil
        }
    }

    private func toggleAxisGizmo() {
        state.showsAxisGizmo.toggle()
        if let existing = axisGizmoNode {
            existing.removeFromParentNode()
            axisGizmoNode = nil
        }
        if state.showsAxisGizmo {
            attachAxisGizmo()
        }
    }

    private func attachAxisGizmo() {
        guard let scene = scnView?.scene else { return }
        let node = SceneBuilder.makeAxisGizmoNode()
        if let camera = scnView?.pointOfView ?? scene.rootNode.childNode(withName: "camera", recursively: true) {
            node.position = SCNVector3(0.7, -0.55, -2)
            let worldAligned = SCNTransformConstraint.orientationConstraint(inWorldSpace: true) { _, _ in
                SCNQuaternion(0, 0, 0, 1)
            }
            node.constraints = [worldAligned]
            camera.addChildNode(node)
        } else {
            scene.rootNode.addChildNode(node)
        }
        axisGizmoNode = node
    }

    private func toggleBedGrid() {
        state.showsBedGrid.toggle()
        if let existing = bedGridNode {
            existing.removeFromParentNode()
            bedGridNode = nil
        }
        if state.showsBedGrid {
            attachBedGrid()
        }
    }

    private func attachBedGrid() {
        guard let scene = scnView?.scene else { return }
        let yOffset = -currentWorldHalfExtents().y
        let node = SceneBuilder.makeBedGridNode(yOffset: yOffset)
        scene.rootNode.addChildNode(node)
        bedGridNode = node
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
