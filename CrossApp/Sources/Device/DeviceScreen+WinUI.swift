#if os(Windows)
import Foundation
import MirageKit
import SwiftCrossUI
import UWP
import WinUI
import WinUIBackend
import WindowsFoundation

/// The emulator's panel in WinUI: VNC frames in a WriteableBitmap shown by
/// an Image, pointer press / move / release (captured) as the finger, mouse
/// wheel as swipe, and Home / Page Up / Page Down as hardware buttons.
struct DeviceScreen: WinUIElementRepresentable {
    let session: DeviceSession
    let profile: DeviceProfile
    /// Size on the stage, in points.
    let width: Int
    let height: Int
    /// Corner radius in points for panel clipping.
    let cornerRadius: Double

    @MainActor
    final class Coordinator {
        let feed = ScreenFeed()
        // The native parent retains the COM object, but not its Swift wrapper.
        // Keep the wrapper alive for the weak frame callback below.
        var border: WinUI.Border?
        var image: WinUI.Image?
        var bitmap: WriteableBitmap?
        var profile: DeviceProfile?
        var pressed = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.ContentControl {
        let host = WinUI.ContentControl()
        host.isTabStop = true
        host.horizontalContentAlignment = .stretch
        host.verticalContentAlignment = .stretch

        let border = WinUI.Border()
        let image = WinUI.Image()
        image.stretch = .fill
        border.child = image
        // A background makes the whole area hit-testable before the first frame.
        let brush = WinUI.SolidColorBrush()
        brush.color = UWP.Color(a: 255, r: 0, g: 0, b: 0)
        border.background = brush
        border.cornerRadius = WinUI.CornerRadius(
            topLeft: cornerRadius,
            topRight: cornerRadius,
            bottomRight: cornerRadius,
            bottomLeft: cornerRadius
        )
        host.content = border

        let c = context.coordinator
        c.border = border
        c.image = image
        c.profile = profile
        c.feed.onFrame = { [weak image, weak c] frame in
            guard let image, let c else { return }
            Self.show(frame, in: image, coordinator: c)
        }
        let feed = c.feed
        func send(_ args: PointerRoutedEventArgs?, down: Bool) {
            guard let args, let point = try? args.getCurrentPoint(border) else { return }
            feed.touch(x: Double(point.position.x), y: Double(point.position.y),
                       viewWidth: border.actualWidth, viewHeight: border.actualHeight, down: down)
        }
        border.pointerPressed.addHandler { [weak host, weak border, weak c] _, args in
            guard let border, let c, let args else { return }
            _ = try? host?.focus(.pointer)
            c.pressed = true
            _ = try? border.capturePointer(args.pointer)
            send(args, down: true)
        }
        border.pointerMoved.addHandler { [weak c] _, args in
            guard let c, c.pressed else { return }
            send(args, down: true)
        }
        border.pointerReleased.addHandler { [weak border, weak c] _, args in
            guard let border, let c, c.pressed, let args else { return }
            c.pressed = false
            send(args, down: false)
            try? border.releasePointerCapture(args.pointer)
        }
        border.pointerCaptureLost.addHandler { [weak c] _, args in
            guard let c, c.pressed else { return }
            c.pressed = false
            send(args, down: false)
        }
        border.pointerWheelChanged.addHandler { [weak border, weak c] _, args in
            guard let border, let c, let args,
                  let point = try? args.getCurrentPoint(border),
                  let props = point.properties else { return }
            let delta = Double(props.mouseWheelDelta)
            guard delta != 0 else { return }
            let dx = props.isHorizontalMouseWheel ? delta : 0
            let dy = props.isHorizontalMouseWheel ? 0 : delta
            c.feed.wheelSwipe(
                deltaX: dx,
                deltaY: dy,
                atX: Double(point.position.x),
                atY: Double(point.position.y),
                viewWidth: border.actualWidth,
                viewHeight: border.actualHeight
            )
            args.handled = true
        }
        host.keyDown.addHandler { [weak c] _, args in
            guard let c, let args, !args.keyStatus.wasKeyDown,
                  let profile = c.profile,
                  let qcode = Self.qcode(args.key) else { return }
            c.feed.key(qcode, down: true, profile: profile)
            args.handled = true
        }
        host.keyUp.addHandler { [weak c] _, args in
            guard let c, let args,
                  let profile = c.profile,
                  let qcode = Self.qcode(args.key) else { return }
            c.feed.key(qcode, down: false, profile: profile)
            args.handled = true
        }
        c.feed.attach(session, panel: (profile.screen.width, profile.screen.height),
                      hasHomeButton: profile.buttons.contains { $0.qcode == "home" })
        return host
    }

    func updateWinUIElement(_ host: WinUI.ContentControl, context: Context) {
        host.width = Double(width)
        host.height = Double(height)
        let c = context.coordinator
        c.profile = profile
        if let border = c.border {
            border.width = Double(width)
            border.height = Double(height)
            border.cornerRadius = WinUI.CornerRadius(
                topLeft: cornerRadius,
                topRight: cornerRadius,
                bottomRight: cornerRadius,
                bottomLeft: cornerRadius
            )
        }
        c.feed.attach(session, panel: (profile.screen.width, profile.screen.height),
                      hasHomeButton: profile.buttons.contains { $0.qcode == "home" })
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.ContentControl, context: Context) -> ViewSize {
        ViewSize(Double(width), Double(height))
    }

    static func dismantleWinUIElement(_ host: WinUI.ContentControl, coordinator: Coordinator) {
        coordinator.feed.detach()
    }

    private static func qcode(_ key: UWP.VirtualKey) -> String? {
        switch key {
        case .home: return "home"
        case .pageUp: return "pgup"
        case .pageDown: return "pgdn"
        default: return nil
        }
    }

    /// Copies a frame (B,G,R,X bytes) into the bitmap, which WinUI reads as BGRA.
    @MainActor
    private static func show(_ frame: VNCClient.Frame, in image: WinUI.Image, coordinator c: Coordinator) {
        guard frame.width > 0, frame.height > 0 else { return }
        var bitmap = c.bitmap
        if bitmap == nil || bitmap!.pixelWidth != Int32(frame.width) || bitmap!.pixelHeight != Int32(frame.height) {
            bitmap = WriteableBitmap(Int32(frame.width), Int32(frame.height))
            c.bitmap = bitmap
            image.source = bitmap
        }
        guard let bitmap, let pixels = bitmap.pixelBuffer, let buffer = try? pixels.buffer else { return }
        let count = min(Int(pixels.length), frame.pixels.count)
        frame.pixels.withUnsafeBytes { src in
            guard let base = src.baseAddress else { return }
            memcpy(buffer, base, count)
        }
        // X is undefined in the frame; WinUI blends on alpha
        var i = 3
        while i < count {
            buffer[i] = 255
            i += 4
        }
        try? bitmap.invalidate()
    }
}
#endif
