import Foundation
import MirageKit

/// `miragectl view`: the panel in the terminal, the mouse as the finger.
/// Frames are drawn on one thread and input is read on another; both only
/// reach the session through the main actor. Returns when the user quits or
/// the device shuts down.
@MainActor
func view(_ s: DeviceSession, profile: DeviceProfile?, title: String, halfBlocks: Bool) async throws {
    let terminal = try Terminal.enter(halfBlocks: halfBlocks)
    terminal.setTitle("Mirage · \(title)")
    let viewButtons = ViewButton.list(from: profile?.buttons ?? [])
    let renderer: ScreenRenderer = terminal.graphics == .halfBlocks
        ? BlockRenderer(terminal, screen: profile?.screen, buttons: viewButtons)
        : KittyRenderer(terminal, screen: profile?.screen, buttons: viewButtons)
    let slot = FrameSlot()
    let layout = Locked<ViewLayout?>(nil)
    let pressedButtons = Locked<Set<String>>([])
    let showControls = Locked(true)
    let quit = Locked(false)
    let token = s.observeFrames { slot.put($0) }

    let rendered = Locked(false)
    let render = Thread {
        var last: VNCClient.Frame?
        var lastSequence = -1
        while true {
            let (next, _, closed) = slot.wait(timeout: 0.1)
            if closed { break }
            if let next { last = next }
            guard let f = last else { continue }
            if let l = renderer.draw(f, in: terminal.size, fresh: f.sequence != lastSequence,
                                     pressed: pressedButtons.value, showControls: showControls.value) {
                layout.value = l
            }
            lastSequence = f.sequence
        }
        rendered.value = true
    }
    render.name = "render"
    render.start()

    let input = TouchInput(terminal, session: s, viewButtons: viewButtons, layout: layout,
                           pressedButtons: pressedButtons, showControls: showControls,
                           onRedraw: { slot.poke() })
    let read = Thread {
        input.run(until: quit)
        quit.value = true
    }
    read.name = "input"
    read.start()

    // Frames and touches go through the main queue, which runs while this waits
    while !quit.value && s.state.isActive {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    quit.value = true
    s.removeObserver(token)
    slot.close()
    while !rendered.value {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    // The input thread lifts a finger or button left down within one poll
    try? await Task.sleep(nanoseconds: 60_000_000)
    terminal.leave()
}

/// The newest frame, handed from the main actor to the render thread.
final class FrameSlot: @unchecked Sendable {
    private let condition = NSCondition()
    private var frame: VNCClient.Frame?
    private var poked = false
    private var closed = false

    func put(_ f: VNCClient.Frame) {
        condition.lock()
        frame = f
        condition.signal()
        condition.unlock()
    }

    func poke() {
        condition.lock()
        poked = true
        condition.signal()
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    /// The frame put since the last call, nil if none came within `timeout`.
    func wait(timeout: TimeInterval) -> (frame: VNCClient.Frame?, poked: Bool, closed: Bool) {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while frame == nil && !poked && !closed {
            if !condition.wait(until: deadline) { break }
        }
        defer {
            frame = nil
            poked = false
        }
        return (frame, poked, closed)
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) {
        _value = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }
}

/// Terminal mouse and keys as the finger and the hardware buttons: left
/// drag touches, clicking side/bottom buttons holds hardware keys, the wheel
/// swipes, right click or Esc swipes back from the left edge, middle click
/// and Home/c/1 press the crown, Page Up/Down and s/2 the side keys.
/// Runs on its own thread.
final class TouchInput: @unchecked Sendable {
    private let terminal: Terminal
    private let session: DeviceSession
    private let viewButtons: [ViewButton]
    /// Button qcodes the device has
    private let buttons: Set<String>
    private let layout: Locked<ViewLayout?>
    private let pressedButtons: Locked<Set<String>>
    private let showControls: Locked<Bool>
    private let onRedraw: @Sendable () -> Void
    private var parser = InputParser()
    /// Placement at touch down, so that a gesture stays consistent
    private var touching: Placement?
    /// Hardware button qcode currently held by mouse press
    private var activeMouseButton: String?
    /// Active visual press counts per qcode (mouse + keyboard)
    private let pressCounts = Locked<[String: Int]>([:])
    /// Finger of a wheel swipe, in panel pixels
    private var scroll: (placement: Placement, x: Double, y: Double, last: Date)?
    private var lastSent: (x: Int, y: Int, down: Bool, time: Date)?
    /// Hardware key presses, one after the other (on the main actor)
    private var pressing: Task<Void, Never>?

    init(_ terminal: Terminal, session: DeviceSession, viewButtons: [ViewButton], layout: Locked<ViewLayout?>,
         pressedButtons: Locked<Set<String>>, showControls: Locked<Bool>, onRedraw: @escaping @Sendable () -> Void) {
        self.terminal = terminal
        self.session = session
        self.viewButtons = viewButtons
        self.buttons = Set(viewButtons.map(\.button.qcode))
        self.layout = layout
        self.pressedButtons = pressedButtons
        self.showControls = showControls
        self.onRedraw = onRedraw
    }

    func run(until quit: Locked<Bool>) {
        defer { lift() }
        while !quit.value {
            guard let bytes = terminal.input.take(timeout: 0.03) else { return }
            for event in bytes.isEmpty ? parser.flush() : parser.feed(bytes) {
                if !handle(event) { return }
            }
            // A wheel swipe ends when the wheel stops
            if let s = scroll, Date().timeIntervalSince(s.last) > 0.15 {
                send(Int(s.x), Int(s.y), down: false, force: true)
                scroll = nil
            }
        }
    }

    /// False to quit.
    private func handle(_ event: InputEvent) -> Bool {
        switch event {
        case .key(.char("q"), let m) where m.ctrl && !m.alt:
            return false
        case .key(.escape, let m):
            if !m.ctrl && !m.alt, let l = layout.value, touching == nil, scroll == nil, activeMouseButton == nil {
                back(l.panel)
            }
        case .key(.home, _):
            press("home")
        case .key(.pageUp, _):
            press("pgup")
        case .key(.pageDown, _):
            press("pgdn")
        case .key(.char(let ch), let m):
            if (ch == "u" || ch == "U") && !m.ctrl && !m.alt {
                let next = !showControls.value
                showControls.value = next
                if !next, let qcode = activeMouseButton {
                    activeMouseButton = nil
                    setButton(qcode, down: false)
                }
                onRedraw()
                break
            }
            if let match = ViewButton.match(key: ch, mods: m, in: viewButtons) {
                press(match.qcode, duration: match.hold ? 1.0 : 0.12)
            }
        case .mouse(let kind, let x, let y):
            guard let l = layout.value else { break }
            let size = terminal.size
            let (px, py) = terminalPixel(x, y, size: size)
            mouse(kind, l, size: size, px, py)
        }
        return true
    }

    private func terminalPixel(_ x: Int, _ y: Int, size: Terminal.Size) -> (Double, Double) {
        if terminal.pixelMouse { return (Double(x) + 0.5, Double(y) + 0.5) }
        return ((Double(x) + 0.5) * Double(size.cellWidth), (Double(y) + 0.5) * Double(size.cellHeight))
    }

    private func mouse(_ kind: MouseKind, _ l: ViewLayout, size: Terminal.Size, _ px: Double, _ py: Double) {
        let p = l.panel
        switch kind {
        case .press(.left):
            guard touching == nil, scroll == nil, activeMouseButton == nil else { return }
            if let hit = l.buttons.first(where: {
                $0.contains(pixelX: px, pixelY: py, cellWidth: size.cellWidth, cellHeight: size.cellHeight)
            }) {
                activeMouseButton = hit.qcode
                setButton(hit.qcode, down: true)
                return
            }
            let (x, y, inside) = p.map(px, py)
            guard inside else { return }
            touching = p
            send(x, y, down: true, force: true)
        case .drag(.left):
            if activeMouseButton != nil { return }
            guard let t = touching else { return }
            let (x, y, _) = t.map(px, py)
            send(x, y, down: true)
        case .release(.left):
            if let qcode = activeMouseButton {
                activeMouseButton = nil
                setButton(qcode, down: false)
                return
            }
            guard let t = touching else { return }
            touching = nil
            let (x, y, _) = t.map(px, py)
            send(x, y, down: false, force: true)
        case .press(.right):
            guard touching == nil, scroll == nil, activeMouseButton == nil else { return }
            back(p)
        case .press(.middle):
            press("home")
        case .scroll(let dx, let dy):
            guard touching == nil, activeMouseButton == nil else { return }
            if scroll == nil {
                let (x, y, inside) = p.map(px, py)
                guard inside else { return }
                scroll = (p, Double(x), Double(y), Date())
                send(x, y, down: true, force: true)
            }
            guard var s = scroll else { return }
            // The content follows the wheel, so the finger moves against it
            let step = Double(min(s.placement.panelWidth, s.placement.panelHeight)) / 16
            s.x = min(max(s.x - Double(dx) * step, 0), Double(s.placement.panelWidth - 1))
            s.y = min(max(s.y + Double(dy) * step, 0), Double(s.placement.panelHeight - 1))
            s.last = Date()
            scroll = s
            send(Int(s.x), Int(s.y), down: true, force: true)
        default:
            break
        }
    }

    /// Back, as on the device: a swipe from the left edge.
    private func back(_ p: Placement) {
        let y = p.panelHeight / 2, to = p.panelWidth * 3 / 5, steps = 8
        for i in 0...steps {
            send(i * to / steps, y, down: true, force: true)
            Thread.sleep(forTimeInterval: 0.016)
        }
        send(to, y, down: false, force: true)
    }

    /// Lifts any held hardware button or finger left down when input ends.
    private func lift() {
        if let qcode = activeMouseButton {
            activeMouseButton = nil
            setButton(qcode, down: false)
        }
        guard touching != nil || scroll != nil, let l = lastSent else { return }
        send(l.x, l.y, down: false, force: true)
        touching = nil
        scroll = nil
    }

    private func send(_ x: Int, _ y: Int, down: Bool, force: Bool = false) {
        let now = Date()
        if let l = lastSent, l.down == down {
            if l.x == x && l.y == y { return }
            // Throttle movement to ~90Hz, like the app's screen view
            if !force && now.timeIntervalSince(l.time) < 0.011 { return }
        }
        lastSent = (x, y, down, now)
        let session = session
        DispatchQueue.main.async {
            MainActor.assumeIsolated { session.touch(x: x, y: y, down: down) }
        }
    }

    private func setButton(_ qcode: String, down: Bool) {
        guard buttons.contains(qcode) else { return }
        markPressed(qcode, down: down)
        let session = session
        enqueueButton {
            await session.button(qcode, down: down)
        }
    }

    private func press(_ qcode: String, duration: TimeInterval = 0.12) {
        guard buttons.contains(qcode) else { return }
        let session = session
        enqueueButton { [self] in
            markPressed(qcode, down: true)
            await session.button(qcode, down: true)
            try? await Task.sleep(nanoseconds: UInt64(duration * 1e9))
            await session.button(qcode, down: false)
            markPressed(qcode, down: false)
        }
    }

    private func enqueueButton(_ work: @escaping @MainActor @Sendable () async -> Void) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                let previous = pressing
                pressing = Task { @MainActor in
                    await previous?.value
                    await work()
                }
            }
        }
    }

    private func markPressed(_ qcode: String, down: Bool) {
        var counts = pressCounts.value
        let next = max(0, (counts[qcode] ?? 0) + (down ? 1 : -1))
        counts[qcode] = next > 0 ? next : nil
        pressCounts.value = counts
        pressedButtons.value = Set(counts.keys)
        onRedraw()
    }
}
