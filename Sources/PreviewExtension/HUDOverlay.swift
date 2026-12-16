import AppKit
import simd

/// Stats rendered in the info HUD overlay.
struct HUDStats {
    let triangleCount: Int
    let vertexCount: Int
    let dimensionsMM: simd_float3
    /// Mesh volume in mm³ (assuming 3D-print convention).
    let volumeMM3: Float
    let fileSize: Int64
    /// Optional 3MF metadata. `nil` for STL.
    let metadata: ThreeMFMetadata?
    /// Optional Bambu/Orca plate JSON (filament weight, print time, machine).
    let bambuPlate: BambuPlateInfo?
    /// Multi-material list (3MF `<basematerials>`). Empty for single-material / STL.
    let materials: [BaseMaterial]
}

/// Stats for a G-code preview. Distinct from `HUDStats` because the available
/// numbers (segments / layers / extruded mm / travel mm / time) don't overlap
/// with mesh stats (triangles / vertices / volume).
struct ToolpathHUDStats {
    let segmentCount: Int
    let layerCount: Int
    let totalExtrudedMM: Float
    let totalTravelMM: Float
    let estimatedSeconds: Double
    let dimensionsMM: simd_float3
    let fileSize: Int64
    let colorMode: String
    var bambuPlate: BambuPlateInfo?
}

/// Translucent panel showing triangle/vertex/bbox/volume/file/metadata. Toggleable via `i`.
@MainActor
final class HUDOverlay: NSVisualEffectView {
    private enum Content {
        case mesh(HUDStats)
        case plate(fileSize: Int64, plateNumber: Int, plateCount: Int, bambuPlate: BambuPlateInfo?)
        case toolpath(ToolpathHUDStats)
    }

    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    let makerWorldButton = NSButton()
    var openListing: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var listing: MakerWorldListing? {
        didSet {
            makerWorldButton.toolTip = listing?.url.absoluteString
            makerWorldButton.isHidden = listing == nil
        }
    }

    private var pendingContent: Content?
    private var needsRender = false

    /// Invoked when the user clicks the close (×) button. Wire to `toggleHUD`.
    var onClose: (() -> Void)?

    var isAcceptingHits = true

    var closeButtonForTesting: NSButton {
        closeButton
    }

    var displayedText: String {
        if needsRender {
            renderContentNow()
        }
        return label.stringValue
    }

    override var isHidden: Bool {
        didSet {
            if !isHidden, needsRender {
                renderIfNeeded()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isAcceptingHits, alphaValue >= 0.05 else {
            return nil
        }
        return super.hitTest(point)
    }

    private func setup() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            material = .windowBackground
            blendingMode = .behindWindow
        } else {
            material = .hudWindow
            blendingMode = .withinWindow
        }
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Model info"))

        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 22
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false

        let linkTitle = String(localized: "Open on MakerWorld")
        makerWorldButton.title = "\(linkTitle) ↗"
        makerWorldButton.setAccessibilityLabel(linkTitle)
        makerWorldButton.isBordered = false
        makerWorldButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        makerWorldButton.contentTintColor = .linkColor
        makerWorldButton.target = self
        makerWorldButton.action = #selector(handleListing)
        makerWorldButton.isHidden = true

        let content = NSStackView(views: [label, makerWorldButton])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        closeButton.title = "×"
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.setButtonType(.momentaryChange)
        closeButton.toolTip = String(localized: "Hide info")
        closeButton.setAccessibilityLabel(String(localized: "Hide info"))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(lessThanOrEqualToConstant: 340),

            content.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),

            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    @objc private func handleClose() {
        onClose?()
    }

    @objc private func handleListing() {
        guard isAcceptingHits, !isHidden, let listing else { return }
        openListing(listing.url)
    }

    func flushPendingStats() {
        renderContentNow()
    }

    func update(stats: HUDStats) {
        pendingContent = .mesh(stats)
        if isHidden {
            needsRender = true
        } else {
            renderIfNeeded()
        }
    }

    func updatePlatePreview(
        fileSize: Int64,
        plateNumber: Int,
        plateCount: Int,
        bambuPlate: BambuPlateInfo?
    ) {
        pendingContent = .plate(
            fileSize: fileSize,
            plateNumber: plateNumber,
            plateCount: plateCount,
            bambuPlate: bambuPlate
        )
        if isHidden {
            needsRender = true
        } else {
            renderIfNeeded()
        }
    }

    func update(toolpathStats stats: ToolpathHUDStats) {
        pendingContent = .toolpath(stats)
        if isHidden {
            needsRender = true
        } else {
            renderIfNeeded()
        }
    }

    private func renderContentNow() {
        guard let content = pendingContent else { return }
        needsRender = false
        switch content {
        case let .mesh(stats):
            label.stringValue = buildMeshText(stats)
        case let .plate(fileSize, plateNumber, plateCount, bambuPlate):
            label.stringValue = buildPlateText(
                fileSize: fileSize,
                plateNumber: plateNumber,
                plateCount: plateCount,
                bambuPlate: bambuPlate
            )
        case let .toolpath(stats):
            label.stringValue = buildToolpathText(stats)
        }
    }

    @discardableResult
    private func renderIfNeeded() -> Bool {
        guard pendingContent != nil else { return false }
        if isHidden {
            needsRender = true
            return false
        }
        renderContentNow()
        return true
    }

    private func sanitize(_ input: String) -> String {
        UntrustedTextSanitizer.singleLine(input, maxScalars: 256)
    }

    private func formatDimensionsMM(_ dims: simd_float3) -> String {
        guard dims.x.isFinite, dims.y.isFinite, dims.z.isFinite else { return "—" }
        return String(
            format: "%.1f \u{00D7} %.1f \u{00D7} %.1f mm",
            dims.x, dims.y, dims.z
        )
    }

    private func fileSizeString(_ fileSize: Int64) -> String {
        fileSize > 0 ? Self.byteCountFormatter.string(fromByteCount: fileSize) : "—"
    }

    private func buildMeshText(_ stats: HUDStats) -> String {
        let dimsStr = formatDimensionsMM(stats.dimensionsMM)

        let volumeStr: String
        if stats.volumeMM3.isFinite, stats.volumeMM3 > 0 {
            let volumeCM3 = stats.volumeMM3 / 1000.0
            volumeStr = volumeCM3.isFinite ? String(format: "%.1f cm³", volumeCM3) : "—"
        } else {
            volumeStr = "—"
        }

        var lines = [
            "\(String(localized: "Triangles")): \(stats.triangleCount.formatted())",
            "\(String(localized: "Vertices")): \(stats.vertexCount.formatted())",
            "\(String(localized: "Bounds")): \(dimsStr)",
            "\(String(localized: "Volume")): \(volumeStr)",
            "\(String(localized: "File")): \(fileSizeString(stats.fileSize))",
        ]

        if let md = stats.metadata {
            if let app = md.application {
                lines.append("\(String(localized: "Slicer")): \(sanitize(app))")
            }
            if let title = md.title {
                lines.append("\(String(localized: "Title")): \(sanitize(title))")
            }
            if let designer = md.designer {
                lines.append("\(String(localized: "Designer")): \(sanitize(designer))")
            }
            if let date = md.creationDate {
                lines.append("\(String(localized: "Created")): \(sanitize(date))")
            }
        }

        if let bp = stats.bambuPlate {
            appendBambuLines(&lines, bp: bp)
        }

        if !stats.materials.isEmpty {
            lines.append("\(String(localized: "Materials")): \(stats.materials.count)")
            for mat in stats.materials.prefix(8) {
                let hex = mat.color.map { c in
                    let r = Int((c.x * 255).rounded())
                    let g = Int((c.y * 255).rounded())
                    let b = Int((c.z * 255).rounded())
                    return String(format: "#%02X%02X%02X", r, g, b)
                } ?? "—"
                let name = mat.name.isEmpty ? "(unnamed)" : sanitize(mat.name)
                lines.append("  \(hex)  \(name)")
            }
            if stats.materials.count > 8 {
                lines.append("  …and \(stats.materials.count - 8) more")
            }
        }

        return lines.joined(separator: "\n")
    }

    private func buildPlateText(
        fileSize: Int64,
        plateNumber: Int,
        plateCount: Int,
        bambuPlate: BambuPlateInfo?
    ) -> String {
        var lines: [String] = []
        if plateNumber > plateCount {
            lines.append(String(format: String(localized: "Plate %d"), plateNumber))
        } else if plateCount > 1 {
            lines.append("\(String(localized: "Plate")): \(plateNumber) / \(plateCount)")
        }
        if let bp = bambuPlate {
            if let title = bp.title, !title.isEmpty {
                lines.append("\(String(localized: "Title")): \(sanitize(title))")
            }
            appendBambuLines(&lines, bp: bp, includeTitle: false)
        }
        lines.append("\(String(localized: "File")): \(fileSizeString(fileSize))")
        return lines.joined(separator: "\n")
    }

    private func appendBambuLines(_ lines: inout [String], bp: BambuPlateInfo, includeTitle: Bool = true) {
        if includeTitle, let title = bp.title, !title.isEmpty {
            lines.append("\(String(localized: "Title")): \(sanitize(title))")
        }
        if let machine = bp.machineId {
            var printerLine = sanitize(machine)
            if let variant = bp.printerVariant, !variant.isEmpty {
                printerLine += " (\(sanitize(variant)))"
            } else if let nozzles = bp.nozzleDiameters, !nozzles.isEmpty {
                let nozzleStr = nozzles.map { String(format: "%.2f", $0) }.joined(separator: "/")
                printerLine += " (\(nozzleStr) mm)"
            }
            lines.append("\(String(localized: "Printer")): \(printerLine)")
        }
        if let g = bp.totalFilamentGrams, g.isFinite {
            lines.append("\(String(localized: "Filament")): \(String(format: "%.1f g", g))")
        } else if let slots = bp.filamentSlots, !slots.isEmpty {
            let slotSum = slots.compactMap(\.usedGrams).reduce(0, +)
            if slotSum.isFinite, slotSum > 0 {
                lines.append("\(String(localized: "Filament")): \(String(format: "%.1f g", slotSum))")
            }
        }
        if let s = bp.predictionSeconds, s > 0 {
            let h = s / 3600
            let m = (s % 3600) / 60
            let timeStr = h > 0 ? "\(h)h \(m)m" : "\(m)m"
            lines.append("\(String(localized: "Print Time")): \(timeStr)")
        }
    }

    private func buildToolpathText(_ stats: ToolpathHUDStats) -> String {
        let dimsStr = formatDimensionsMM(stats.dimensionsMM)

        let etaStr: String
        if stats.estimatedSeconds.isFinite, stats.estimatedSeconds > 0 {
            let etaSeconds = Int(stats.estimatedSeconds.rounded())
            etaStr = String(
                format: "%dh %02dm %02ds",
                etaSeconds / 3600,
                (etaSeconds % 3600) / 60,
                etaSeconds % 60
            )
        } else {
            etaStr = "—"
        }

        let extruded = stats.totalExtrudedMM.isFinite ? stats.totalExtrudedMM : 0
        let travel = stats.totalTravelMM.isFinite ? stats.totalTravelMM : 0

        var lines = [
            "\(String(localized: "Layers")): \(stats.layerCount.formatted())",
            "\(String(localized: "Segments")): \(stats.segmentCount.formatted())",
            "\(String(localized: "Extruded")): \(String(format: "%.1f mm", extruded))",
            "\(String(localized: "Travel")): \(String(format: "%.1f mm", travel))",
            "\(String(localized: "Bounds")): \(dimsStr)",
            "\(String(localized: "Color Mode")): \(stats.colorMode)",
            "\(String(localized: "File")): \(fileSizeString(stats.fileSize))",
        ]
        if let plate = stats.bambuPlate { appendBambuLines(&lines, bp: plate) }
        if (stats.bambuPlate?.predictionSeconds ?? 0) <= 0 {
            lines.append("\(String(localized: "Print Time")): \(etaStr)")
        }
        return lines.joined(separator: "\n")
    }
}
