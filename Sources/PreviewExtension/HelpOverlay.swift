import AppKit

/// Static keyboard cheat sheet shown via the `?` overlay.
let keyboardShortcuts: [(key: String, action: String)] = [
    ("i", String(localized: "Toggle info HUD")),
    ("r / 0", String(localized: "Reset camera view")),
    ("o", String(localized: "Orthographic / perspective camera")),
    ("w", String(localized: "Wireframe view")),
    ("g", String(localized: "Print-bed grid")),
    ("a", String(localized: "XYZ axis gizmo")),
    ("1–6", String(localized: "Camera presets (top/bottom/front/back/left/right)")),
    ("⏎", String(localized: "Load 3D mesh (from plate thumbnail)")),
    ("← →", String(localized: "Cycle plates (Bambu 3MF)")),
    ("↑ ↓", String(localized: "Step G-code layers")),
    ("l", String(localized: "Single-layer / cumulative G-code view")),
    ("c", String(localized: "Cycle G-code color mode")),
    ("p", String(localized: "Play/pause G-code animation")),
    ("?", String(localized: "Show this help")),
]

/// Centered translucent panel listing all keyboard shortcuts. Click outside dismisses.
final class HelpOverlay: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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

        label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])

        let header = String(localized: "Keyboard shortcuts")
        let body = keyboardShortcuts
            .map { "  \($0.key.padding(toLength: 6, withPad: " ", startingAt: 0)) \($0.action)" }
            .joined(separator: "\n")
        label.stringValue = "\(header)\n\(body)"
        setAccessibilityRole(.popover)
        setAccessibilityLabel(header)
    }
}
