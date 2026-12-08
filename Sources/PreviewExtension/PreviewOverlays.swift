import AppKit

/// "Show 3D" push button shown over the embedded thumbnail when the user opts in to a 3D render.
class Show3DButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        title = String(localized: "Show 3D")
        bezelStyle = .push
        setButtonType(.momentaryPushIn)
        font = .systemFont(ofSize: NSFont.systemFontSize)
        toolTip = String(localized: "Load interactive 3D model (Return)")
    }
}

/// Determinate progress indicator shown while a 3MF mesh is being parsed and rendered.
final class LoadingOverlay: NSVisualEffectView {
    private let progressBar = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")

    var progress: Double = 0 {
        didSet {
            guard progress.isFinite else { return }
            let clamped = min(1.0, max(0.0, progress))
            progressBar.doubleValue = clamped * 100
            let pct = Int(clamped * 100)
            label.stringValue = String(
                format: String(localized: "Loading 3D… %d%%"),
                pct
            )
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

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.doubleValue = 0
        progressBar.controlSize = .regular
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = String(format: String(localized: "Loading 3D… %d%%"), 0)
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(progressBar)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),

            progressBar.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            progressBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            progressBar.widthAnchor.constraint(equalToConstant: 80),

            heightAnchor.constraint(equalToConstant: 28),
        ])
    }
}
