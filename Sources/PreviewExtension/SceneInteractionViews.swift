import AppKit
import SceneKit
import simd

/// SCNView subclass: scroll/pinch = zoom (FOV or orthographic scale), right-drag = pan, left-drag = orbit.
/// Forwards keyDown to a callback so the controller handles HUD/wireframe/preset shortcuts.
class ZoomSCNView: SCNView {
    static let minFOV: CGFloat = 10
    static let maxFOV: CGFloat = 75
    static let minOrthoScale: Double = 0.15
    static let maxOrthoScale: Double = 8.0

    private var isPanning = false
    private var lastPanPoint: NSPoint = .zero

    /// Returns true if the event was consumed.
    var keyDownHandler: ((NSEvent) -> Bool)?

    override var acceptsFirstResponder: Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        true
    }

    override func keyDown(with event: NSEvent) {
        if keyDownHandler?(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let camera = pointOfView?.camera, event.scrollingDeltaY.isFinite else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.2 : 1.0)
        if camera.usesOrthographicProjection {
            let factor = max(0.8, min(1.25, 1.0 - Double(delta) * 0.01))
            camera.orthographicScale = min(
                max(camera.orthographicScale * factor, Self.minOrthoScale),
                Self.maxOrthoScale
            )
        } else {
            let newFOV = camera.fieldOfView - delta
            camera.fieldOfView = min(max(newFOV, Self.minFOV), Self.maxFOV)
        }
    }

    override func magnify(with event: NSEvent) {
        guard let camera = pointOfView?.camera, event.magnification.isFinite else {
            super.magnify(with: event)
            return
        }
        let factor = max(0.5, min(2.0, 1.0 - Double(event.magnification)))
        if camera.usesOrthographicProjection {
            camera.orthographicScale = min(
                max(camera.orthographicScale * factor, Self.minOrthoScale),
                Self.maxOrthoScale
            )
        } else {
            let scaledFOV = CGFloat(Double(camera.fieldOfView) * factor)
            camera.fieldOfView = min(max(scaledFOV, Self.minFOV), Self.maxFOV)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        isPanning = true
        lastPanPoint = event.locationInWindow
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard isPanning, let cameraNode = pointOfView else { return }
        let current = event.locationInWindow
        let viewHeight = Float(max(bounds.height, 200))

        // Scale world-space pan speed to the visible vertical span at the origin so cursor
        // drag feels 1:1 whether zoomed out or zoomed tightly into fine detail.
        let visibleHeight: Float
        if let camera = cameraNode.camera, camera.usesOrthographicProjection {
            visibleHeight = Float(camera.orthographicScale * 2.0)
        } else {
            let dist = min(max(0.25, simd_length(cameraNode.simdWorldPosition)), 100.0)
            let fovRadians = Float(cameraNode.camera?.fieldOfView ?? 45) * .pi / 180
            visibleHeight = 2.0 * dist * tan(fovRadians * 0.5)
        }
        let unitsPerPoint = visibleHeight / viewHeight
        let dx = Float(current.x - lastPanPoint.x) * unitsPerPoint
        let dy = Float(current.y - lastPanPoint.y) * unitsPerPoint
        lastPanPoint = current

        let right = cameraNode.simdWorldRight
        let up = cameraNode.simdWorldUp
        let translation = right * -dx + up * -dy
        guard translation.x.isFinite, translation.y.isFinite, translation.z.isFinite else { return }
        cameraNode.simdWorldPosition += translation
    }

    override func rightMouseUp(with _: NSEvent) {
        isPanning = false
    }
}

/// Plain NSView that can become first responder and forwards keyDown to a callback.
/// Used as the controller's root view so `?` and arrow keys are captured even before
/// the SCNView (which is the usual key target) has been added.
final class KeyableView: NSView {
    var keyDownHandler: ((NSEvent) -> Bool)?

    override var acceptsFirstResponder: Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Only become first responder if nothing else has claimed it. Some Quick Look
        // chrome (search fields, etc.) may legitimately want focus; we don't steal it.
        guard let window else { return }
        let current = window.firstResponder
        if current == nil || current === window {
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if keyDownHandler?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}
