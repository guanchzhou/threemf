import AppKit

/// Compact slider + label + mode toggle pinned at the bottom of the preview to scrub
/// through G-code layers cumulatively (`0...layer`) or one layer at a time (`layer...layer`).
final class LayerScrubber: NSVisualEffectView {
    private let slider = NSSlider()
    private let label = NSTextField(labelWithString: "")
    private let modeButton = NSButton()
    private let layerCount: Int

    var singleLayerOnly = false {
        didSet {
            updateModeButton()
            updateLabel()
        }
    }

    var onChange: ((Int) -> Void)?
    var onToggleSingleLayer: (() -> Void)?

    init(layerCount: Int) {
        self.layerCount = max(1, layerCount)
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var currentLayer: Int {
        Int(slider.doubleValue.rounded())
    }

    func setLayer(_ layer: Int) {
        let clamped = max(0, min(layerCount - 1, layer))
        slider.doubleValue = Double(clamped)
        updateLabel()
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

        slider.minValue = 0
        slider.maxValue = Double(max(0, layerCount - 1))
        slider.doubleValue = slider.maxValue
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged(_:))
        slider.setAccessibilityLabel(String(localized: "Layer"))
        slider.translatesAutoresizingMaskIntoConstraints = false

        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        updateLabel()

        modeButton.bezelStyle = .inline
        modeButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        modeButton.target = self
        modeButton.action = #selector(modeButtonTapped)
        modeButton.toolTip = String(localized: "Toggle single-layer vs cumulative view (L)")
        modeButton.setAccessibilityLabel(String(localized: "Toggle single-layer vs cumulative view (L)"))
        modeButton.setContentHuggingPriority(.required, for: .horizontal)
        modeButton.translatesAutoresizingMaskIntoConstraints = false
        updateModeButton()

        addSubview(label)
        addSubview(slider)
        addSubview(modeButton)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            slider.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            slider.trailingAnchor.constraint(equalTo: modeButton.leadingAnchor, constant: -10),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            modeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            modeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    @objc private func sliderChanged(_: Any?) {
        updateLabel()
        onChange?(currentLayer)
    }

    @objc private func modeButtonTapped() {
        onToggleSingleLayer?()
    }

    private func updateModeButton() {
        modeButton.title = singleLayerOnly
            ? String(localized: "Single")
            : String(localized: "All ≤")
    }

    private func updateLabel() {
        let n = layerCount
        let i = currentLayer + 1
        label.stringValue = String(
            format: String(localized: "Layer %d / %d"),
            i, n
        )
    }
}
