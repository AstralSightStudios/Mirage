import Foundation
import MirageKit

/// What the native screen views share: frames from a session, the pointer as
/// a finger in panel pixels, dark-screen wake-on-click, wheel-to-swipe, and
/// hardware key forwarding.
@MainActor
final class ScreenFeed {
    private(set) weak var session: DeviceSession?
    private var token: UUID?
    private var lastSequence = -1
    private var lastPoint: (x: Int, y: Int)?
    private var fingerDown = false
    private var lastMove = Date.distantPast
    private var waking = false
    private var hasHomeButton = false
    private var swipeTask: Task<Void, Never>?
    private(set) var panel = (width: 1, height: 1)

    /// Called on the main thread with every new frame.
    var onFrame: ((VNCClient.Frame) -> Void)?

    func attach(_ s: DeviceSession, panel: (width: Int, height: Int), hasHomeButton: Bool = false) {
        self.hasHomeButton = hasHomeButton
        guard session !== s else { return }
        detach()
        self.hasHomeButton = hasHomeButton
        session = s
        self.panel = panel
        token = s.observeFrames { [weak self] frame in self?.deliver(frame) }
    }

    func detach() {
        swipeTask?.cancel()
        swipeTask = nil
        if let token, let session { session.removeObserver(token) }
        token = nil
        session = nil
        lastSequence = -1
        lastPoint = nil
        fingerDown = false
        waking = false
    }

    private func deliver(_ frame: VNCClient.Frame) {
        guard frame.sequence != lastSequence else { return }
        lastSequence = frame.sequence
        panel = (frame.width, frame.height)
        onFrame?(frame)
    }

    /// Returns true if the screen appears powered off (all sampled pixels dark).
    private func isDark(_ frame: VNCClient.Frame) -> Bool {
        let bytes = frame.pixels
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] > 8 || bytes[i + 1] > 8 || bytes[i + 2] > 8 { return false }
            i += 16
        }
        return true
    }

    /// A pointer position in a view of `viewSize` points.
    func touch(x: Double, y: Double, viewWidth: Double, viewHeight: Double, down: Bool) {
        guard let session else { return }
        let px = Int(x / max(viewWidth, 1) * Double(panel.width))
        let py = Int(y / max(viewHeight, 1) * Double(panel.height))
        let pt = (x: max(0, min(panel.width - 1, px)), y: max(0, min(panel.height - 1, py)))

        if down && !fingerDown && hasHomeButton {
            // Watches with a physical home/crown button wake cleanly via "home"
            // instead of sending a blind touch. Buttonless bands (e.g. Band 9/10/11)
            // wake via touchscreen tap/double-tap gestures (hynitron_ts / zinitix),
            // so their touches must pass straight through.
            if let frame = session.latestFrame, isDark(frame) {
                if !waking {
                    waking = true
                    Task { @MainActor [weak self, weak session] in
                        await session?.press("home")
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        self?.waking = false
                    }
                }
                return
            }
        }

        if down != fingerDown {
            if !down && !fingerDown { return }
            // presses and releases always go out immediately
            fingerDown = down
            lastPoint = pt
            lastMove = Date()
            session.touch(x: pt.x, y: pt.y, down: down)
            if !down { lastPoint = nil }
            return
        }
        guard down, pt.x != lastPoint?.x || pt.y != lastPoint?.y else { return }
        // moves at ~90 Hz, so the firmware's touch queue keeps up
        let now = Date()
        guard now.timeIntervalSince(lastMove) >= 0.011 else { return }
        lastPoint = pt
        lastMove = now
        session.touch(x: pt.x, y: pt.y, down: true)
    }

    /// Translates a mouse-wheel notch into a smooth touch drag on the panel.
    func wheelSwipe(deltaX: Double, deltaY: Double, atX: Double, atY: Double,
                    viewWidth: Double, viewHeight: Double) {
        guard let session, !fingerDown else { return }
        let startX = max(8, min(panel.width - 9, Int(atX / max(viewWidth, 1) * Double(panel.width))))
        let startY = max(8, min(panel.height - 9, Int(atY / max(viewHeight, 1) * Double(panel.height))))
        let stepX = deltaX == 0 ? 0 : (deltaX > 0 ? 1 : -1) * min(panel.width / 3, max(48, Int(abs(deltaX))))
        let stepY = deltaY == 0 ? 0 : (deltaY > 0 ? 1 : -1) * min(panel.height / 3, max(64, Int(abs(deltaY))))
        let endX = max(4, min(panel.width - 5, startX + stepX))
        let endY = max(4, min(panel.height - 5, startY + stepY))
        guard endX != startX || endY != startY else { return }

        swipeTask?.cancel()
        swipeTask = Task { @MainActor [weak session] in
            guard let session else { return }
            let steps = 6
            session.touch(x: startX, y: startY, down: true)
            for i in 1...steps {
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 14_000_000)
                let t = Double(i) / Double(steps)
                let x = startX + Int(Double(endX - startX) * t)
                let y = startY + Int(Double(endY - startY) * t)
                session.touch(x: x, y: y, down: true)
            }
            session.touch(x: endX, y: endY, down: false)
        }
    }

    /// Home / Page Up / Page Down press the profile's hardware buttons.
    func key(_ qcode: String, down: Bool, profile: DeviceProfile) {
        guard let session, profile.buttons.contains(where: { $0.qcode == qcode }) else { return }
        Task { await session.button(qcode, down: down) }
    }
}
