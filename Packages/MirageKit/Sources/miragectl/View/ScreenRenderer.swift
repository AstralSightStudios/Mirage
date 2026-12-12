import CTerminal
import Foundation
import MirageKit

/// Where the panel shows on the terminal, in terminal pixels.
struct Placement: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var panelWidth: Int
    var panelHeight: Int

    /// Panel pixel at terminal pixel (px, py), clamped to the panel, and
    /// whether the point is on it.
    func map(_ px: Double, _ py: Double) -> (x: Int, y: Int, inside: Bool) {
        let rx = (px - x) / width, ry = (py - y) / height
        let inside = (0..<1).contains(rx) && (0..<1).contains(ry)
        let vx = Int((rx * Double(panelWidth)).rounded(.down))
        let vy = Int((ry * Double(panelHeight)).rounded(.down))
        return (min(max(vx, 0), panelWidth - 1), min(max(vy, 0), panelHeight - 1), inside)
    }
}

/// A hardware button with assigned terminal keyboard shortcuts.
struct ViewButton: Equatable {
    var button: DeviceProfile.HardwareButton
    var numberKey: Character?
    var letterKey: Character?
    var badge: String

    static func list(from buttons: [DeviceProfile.HardwareButton]) -> [ViewButton] {
        let crownIdx = buttons.firstIndex { $0.placement == .crown }
            ?? buttons.firstIndex { $0.qcode == "home" }
        let sideIdx = buttons.indices.first { $0 != crownIdx && ($0 == buttons.firstIndex { $0.placement == .rightLower || $0.qcode == "pgdn" }) }
            ?? buttons.indices.first { $0 != crownIdx }
        return buttons.enumerated().map { idx, btn in
            let num: Character? = idx < 9 ? Character("\(idx + 1)") : nil
            let letter: Character? = idx == crownIdx ? "c" : (idx == sideIdx ? "s" : nil)
            let badge: String
            switch (num, letter) {
            case let (n?, l?): badge = "\(n)/\(l)"
            case let (n?, nil): badge = "\(n)"
            case let (nil, l?): badge = "\(l)"
            case (nil, nil): badge = "•"
            }
            return ViewButton(button: btn, numberKey: num, letterKey: letter, badge: badge)
        }
    }

    static func match(key ch: Character, mods: Mods, in buttons: [ViewButton]) -> (qcode: String, hold: Bool)? {
        guard !mods.ctrl, !mods.alt else { return nil }
        let lower = Character(String(ch).lowercased())
        let hold = (ch.isUppercase || mods.shift) && !ch.isNumber
        for entry in buttons {
            if entry.numberKey == ch && !mods.shift {
                return (entry.button.qcode, false)
            }
            if let l = entry.letterKey, lower == l {
                return (entry.button.qcode, hold)
            }
        }
        return nil
    }
}

/// Clickable button region on the terminal grid.
struct ButtonHitbox: Equatable {
    var qcode: String
    var label: String
    var badge: String
    var column: Int
    var row: Int
    var width: Int
    var height: Int
    var isBox: Bool

    func contains(pixelX px: Double, pixelY py: Double, cellWidth: Int, cellHeight: Int) -> Bool {
        let x0 = Double(column * cellWidth), y0 = Double(row * cellHeight)
        let x1 = Double((column + width) * cellWidth), y1 = Double((row + height) * cellHeight)
        return px >= x0 && px < x1 && py >= y0 && py < y1
    }
}

/// Everything laid out in the terminal: the screen panel and any clickable buttons.
struct ViewLayout: Equatable {
    var panel: Placement
    var buttons: [ButtonHitbox]
}

/// Computes the panel's available area alongside side/bottom hardware buttons
/// and draws the button chrome + bottom hint bar.
enum ViewChrome {
    /// Computes chrome reservations and button placement around a panel of
    /// `(panelCols, panelRows)` placed at `(panelCol, panelRow)`.
    static func measure(size: Terminal.Size, buttons: [ViewButton], showControls: Bool,
                        panelWidth vw: Int, panelHeight vh: Int,
                        fit: (_ availCols: Int, _ availRows: Int) -> (cols: Int, rows: Int))
        -> (availCols: Int, availRows: Int, panelCol: Int, panelRow: Int, panelCols: Int, panelRows: Int, hitboxes: [ButtonHitbox], hintRow: Int?)
    {
        guard showControls else {
            let full = fit(size.columns, size.rows)
            let pCol = (size.columns - full.cols) / 2
            let pRow = (size.rows - full.rows) / 2
            return (size.columns, size.rows, pCol, pRow, full.cols, full.rows, [], nil)
        }
        let hintRow: Int? = size.rows >= 6 ? size.rows - 1 : nil
        let workRows = size.rows - (hintRow == nil ? 0 : 1)
        let full = fit(size.columns, workRows)

        guard !buttons.isEmpty, workRows >= 6 else {
            let pCol = (size.columns - full.cols) / 2
            let pRow = (workRows - full.rows) / 2
            return (size.columns, workRows, pCol, pRow, full.cols, full.rows, [], hintRow)
        }

        let leftEntries = buttons.filter { $0.button.placement == .left }
        let rightEntries = buttons.filter { $0.button.placement != .left }

        func sideBoxWidth(_ group: [ViewButton]) -> Int {
            guard !group.isEmpty else { return 0 }
            let maxText = group.map { min(displayWidth("\($0.badge) \($0.button.title)"), 18) }.max() ?? 6
            return maxText + 4
        }

        let leftBoxW = sideBoxWidth(leftEntries)
        let rightBoxW = sideBoxWidth(rightEntries)
        let gap = 2
        let leftReserve = leftEntries.isEmpty ? 0 : leftBoxW + gap
        let rightReserve = rightEntries.isEmpty ? 0 : rightBoxW + gap
        let sideAvailCols = size.columns - leftReserve - rightReserve

        if sideAvailCols >= 16, max(leftEntries.count, rightEntries.count) * 3 <= workRows {
            let sided = fit(sideAvailCols, workRows)
            if sided.cols * 10 >= full.cols * 6 {
                let totalCols = leftReserve + sided.cols + rightReserve
                let startCol = (size.columns - totalCols) / 2
                let pCol = startCol + leftReserve
                let pRow = (workRows - sided.rows) / 2
                var boxes: [ButtonHitbox] = []
                boxes += placeSideBoxes(leftEntries, atCol: startCol, boxWidth: leftBoxW,
                                        panelRow: pRow, panelRows: sided.rows, workRows: workRows)
                boxes += placeSideBoxes(rightEntries, atCol: pCol + sided.cols + gap, boxWidth: rightBoxW,
                                        panelRow: pRow, panelRows: sided.rows, workRows: workRows)
                return (sideAvailCols, workRows, pCol, pRow, sided.cols, sided.rows, boxes, hintRow)
            }
        }

        // Fallback for narrow terminals: compact 1-row clickable buttons above the hint bar
        let stripRow = workRows - 1
        let compactAvailRows = max(1, workRows - 1)
        let compact = fit(size.columns, compactAvailRows)
        let pCol = (size.columns - compact.cols) / 2
        let pRow = (compactAvailRows - compact.rows) / 2
        let boxes = placeStripButtons(buttons, row: stripRow, maxCols: size.columns)
        return (size.columns, compactAvailRows, pCol, pRow, compact.cols, compact.rows, boxes, hintRow)
    }

    private static func placeSideBoxes(_ entries: [ViewButton], atCol col: Int, boxWidth: Int,
                                       panelRow: Int, panelRows: Int, workRows: Int) -> [ButtonHitbox] {
        guard !entries.isEmpty else { return [] }
        let maxTop = max(0, workRows - 3)
        let spanTop = max(0, panelRow)
        let spanBottom = min(maxTop, panelRow + max(panelRows - 3, 0))
        let span = max(0, spanBottom - spanTop)

        var desired: [Int] = entries.map { e in
            let frac: Double
            switch e.button.placement {
            case .rightUpper: frac = 0.22
            case .crown: frac = 0.28
            case .left: frac = 0.50
            case .rightLower: frac = 0.68
            }
            return spanTop + Int((Double(span) * frac).rounded())
        }
        // Resolve vertical overlaps while staying inside [0, maxTop]
        for i in 1..<desired.count {
            desired[i] = max(desired[i], desired[i - 1] + 3)
        }
        if let last = desired.last, last > maxTop {
            desired[desired.count - 1] = maxTop
            for i in stride(from: desired.count - 2, through: 0, by: -1) {
                desired[i] = min(desired[i], desired[i + 1] - 3)
            }
        }
        return zip(entries, desired).map { entry, top in
            let innerW = boxWidth - 4
            let text = truncateDisplay("\(entry.badge) \(entry.button.title)", maxCols: innerW)
            return ButtonHitbox(qcode: entry.button.qcode, label: text, badge: entry.badge,
                                column: col, row: top, width: boxWidth, height: 3, isBox: true)
        }
    }

    private static func placeStripButtons(_ entries: [ViewButton], row: Int, maxCols: Int) -> [ButtonHitbox] {
        let sep = 2
        var items = entries.map { entry -> (ViewButton, String, Int) in
            let text = "\(entry.badge) \(entry.button.title)"
            return (entry, text, displayWidth(text) + 2)
        }
        let total = items.reduce(0) { $0 + $1.2 } + max(0, items.count - 1) * sep
        if total > maxCols, !items.isEmpty {
            let budget = max(4, (maxCols - max(0, items.count - 1) * sep) / items.count - 2)
            items = items.map { entry, text, _ in
                let t = truncateDisplay(text, maxCols: budget)
                return (entry, t, displayWidth(t) + 2)
            }
        }
        let used = items.reduce(0) { $0 + $1.2 } + max(0, items.count - 1) * sep
        var col = max(0, (maxCols - used) / 2)
        var out: [ButtonHitbox] = []
        for (entry, text, w) in items {
            guard col + w <= maxCols else { break }
            out.append(ButtonHitbox(qcode: entry.button.qcode, label: text, badge: entry.badge,
                                    column: col, row: row, width: w, height: 1, isBox: false))
            col += w + sep
        }
        return out
    }

    static func drawOverlay(into out: inout [UInt8], size: Terminal.Size,
                            hitboxes: [ButtonHitbox], hintRow: Int?,
                            buttons: [ViewButton], pressed: Set<String>) {
        for box in hitboxes {
            let active = pressed.contains(box.qcode)
            if box.isBox {
                let innerW = max(0, box.width - 2)
                let padTotal = max(0, innerW - 1 - displayWidth(box.label))
                let content = " " + box.label + String(repeating: " ", count: padTotal)
                let bar = String(repeating: "─", count: innerW)
                let style = active ? "\u{1B}[1;7m" : "\u{1B}[2m"
                let textStyle = active ? "\u{1B}[1;7m" : "\u{1B}[0m"
                out.append("\u{1B}[\(box.row + 1);\(box.column + 1)H\(style)╭\(bar)╮\u{1B}[0m")
                out.append("\u{1B}[\(box.row + 2);\(box.column + 1)H\(style)│\u{1B}[0m\(textStyle)\(content)\u{1B}[0m\(style)│\u{1B}[0m")
                out.append("\u{1B}[\(box.row + 3);\(box.column + 1)H\(style)╰\(bar)╯\u{1B}[0m")
            } else {
                let style = active ? "\u{1B}[1;7m" : "\u{1B}[0;2m"
                out.append("\u{1B}[\(box.row + 1);\(box.column + 1)H\(style)[\(box.label)]\u{1B}[0m")
            }
        }
        if let hintRow {
            var parts: [String] = []
            for entry in buttons {
                parts.append("\(entry.badge) \(entry.button.title)")
            }
            if buttons.contains(where: { $0.letterKey != nil }) {
                parts.append("C/S Hold")
            }
            if buttons.isEmpty {
                parts.append("Wheel Scroll")
            }
            parts.append("Esc Back")
            parts.append("u Hide")
            parts.append("^Q Quit")
            let raw = parts.joined(separator: " · ")
            let text = truncateDisplay(raw, maxCols: size.columns)
            let padLeft = max(0, (size.columns - displayWidth(text)) / 2)
            let padRight = max(0, size.columns - padLeft - displayWidth(text))
            out.append("\u{1B}[\(hintRow + 1);1H\u{1B}[0;2m")
            out.append(String(repeating: " ", count: padLeft))
            out.append(text)
            out.append(String(repeating: " ", count: padRight))
            out.append("\u{1B}[0m")
        }
    }

    private static func displayWidth(_ s: String) -> Int {
        var width = 0
        for scalar in s.unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.generalCategory == .nonspacingMark {
                continue
            }
            width += isWideScalar(scalar.value) ? 2 : 1
        }
        return width
    }

    private static func truncateDisplay(_ s: String, maxCols: Int) -> String {
        guard maxCols > 0 else { return "" }
        if displayWidth(s) <= maxCols { return s }
        var out = ""
        var used = 0
        for ch in s {
            let w = displayWidth(String(ch))
            if used + w + 1 > maxCols {
                if used + 1 <= maxCols { out.append("…") }
                break
            }
            out.append(ch)
            used += w
        }
        return out
    }

    private static func isWideScalar(_ v: UInt32) -> Bool {
        (0x1100...0x115F).contains(v)
            || (0x2E80...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F300...0x1FAFF).contains(v)
            || (0x20000...0x3FFFF).contains(v)
    }
}

/// Used by the render thread only.
protocol ScreenRenderer: AnyObject, Sendable {
    /// Draws the frame or updated button chrome if needed. Returns the
    /// layout when it changed.
    func draw(_ frame: VNCClient.Frame, in size: Terminal.Size, fresh: Bool, pressed: Set<String>,
              showControls: Bool) -> ViewLayout?
}

/// Coverage of the panel's glass per pixel, so that a round watch is round:
/// 255 inside, 0 outside the circle or rounded corners.
private func panelMask(width: Int, height: Int, screen: DeviceProfile.Screen?) -> [UInt8] {
    var mask = [UInt8](repeating: 255, count: width * height)
    guard let screen else { return mask }
    let w = Double(width), h = Double(height)
    let scale = w / Double(max(screen.width, 1))
    let r = screen.shape == .circle ? min(w, h) / 2 : min(screen.cornerRadius * scale, min(w, h) / 2)
    guard r > 0 else { return mask }
    for y in 0..<height {
        let cy = Double(y) + 0.5
        let dy = max(r - cy, cy - (h - r), 0)
        guard dy > 0 else { continue }
        for x in 0..<width {
            let cx = Double(x) + 0.5
            let dx = max(r - cx, cx - (w - r), 0)
            guard dx > 0 else { continue }
            let cover = min(max(r - (dx * dx + dy * dy).squareRoot() + 0.5, 0), 1)
            mask[y * width + x] = UInt8(cover * 255)
        }
    }
    return mask
}

private extension Array where Element == UInt8 {
    mutating func append(_ s: String) {
        append(contentsOf: s.utf8)
    }
}

// MARK: Kitty graphics

/// Draws frames with the kitty graphics protocol at the panel's resolution;
/// the terminal scales them. The image is padded with transparent pixels to
/// the aspect ratio of the cells it fills, so the panel keeps its own.
final class KittyRenderer: ScreenRenderer, @unchecked Sendable {
    private struct Layout: Equatable {
        var size: Terminal.Size
        var canvasWidth: Int
        var canvasHeight: Int
        var columns: Int
        var rows: Int
        var column: Int
        var row: Int
        var hitboxes: [ButtonHitbox]
        var hintRow: Int?
        var showControls: Bool
        var viewLayout: ViewLayout
    }

    private static let chunk = 4096

    private let terminal: Terminal
    private let screen: DeviceProfile.Screen?
    private let buttons: [ViewButton]
    private var sharedMemory: Bool
    private var layout: Layout?
    private var lastPressed: Set<String> = []
    private var mask: [UInt8] = []
    private var canvas: [UInt8] = []
    private var out: [UInt8] = []
    /// Image currently on screen, 0 if none
    private var imageID = 0
    private var shmSequence = 0

    init(_ terminal: Terminal, screen: DeviceProfile.Screen?, buttons: [ViewButton]) {
        self.terminal = terminal
        self.screen = screen
        self.buttons = buttons
        sharedMemory = terminal.graphics == .kittySharedMemory
    }

    func draw(_ frame: VNCClient.Frame, in size: Terminal.Size, fresh: Bool, pressed: Set<String>,
              showControls: Bool) -> ViewLayout? {
        let (vw, vh) = (frame.width, frame.height)
        guard vw > 0, vh > 0, frame.pixels.count >= vw * vh * 4 else { return nil }
        let l = Self.layout(size, vw, vh, buttons: buttons, showControls: showControls)
        let moved = layout != l
        let chromeChanged = moved || pressed != lastPressed
        guard fresh || chromeChanged else { return nil }

        out.removeAll(keepingCapacity: true)
        // Synchronized output: the terminal shows the whole update at once
        out.append("\u{1B}[?2026h")
        if moved {
            // Drop the previous placement and any leftover from a resize
            out.append("\u{1B}_Ga=d,d=A,q=2\u{1B}\\\u{1B}[2J")
        }
        if fresh || moved {
            if moved { canvas = [UInt8](repeating: 0, count: l.canvasWidth * l.canvasHeight * 4) }
            if mask.count != vw * vh { mask = panelMask(width: vw, height: vh, screen: screen) }
            fill(frame, l)

            // Alternate between two images and delete the old one only once the
            // new one is placed, so that the screen never shows neither
            let shown = imageID
            imageID = shown == 1 ? 2 : 1
            out.append("\u{1B}[\(l.row + 1);\(l.column + 1)H")
            let keys = "a=T,f=32,s=\(l.canvasWidth),v=\(l.canvasHeight),i=\(imageID),c=\(l.columns),r=\(l.rows),C=1,q=2"
            if !(sharedMemory && encodeSharedMemory(keys)) { encodeDirect(keys) }
            if shown != 0 { out.append("\u{1B}_Ga=d,d=I,i=\(shown),q=2\u{1B}\\") }
        }
        if chromeChanged {
            ViewChrome.drawOverlay(into: &out, size: size, hitboxes: l.hitboxes, hintRow: l.hintRow,
                                   buttons: buttons, pressed: pressed)
        }
        out.append("\u{1B}[?2026l")
        terminal.write(out)

        layout = l
        lastPressed = pressed
        return moved ? l.viewLayout : nil
    }

    /// Fits the panel alongside any hardware button chrome, centered, in whole cells.
    private static func layout(_ size: Terminal.Size, _ vw: Int, _ vh: Int, buttons: [ViewButton],
                               showControls: Bool) -> Layout {
        let cw = Double(size.cellWidth), ch = Double(size.cellHeight)
        func fit(_ availCols: Int, _ availRows: Int) -> (cols: Int, rows: Int) {
            let s = min(Double(availCols) * cw / Double(vw), Double(availRows) * ch / Double(vh))
            let cols = min(availCols, max(1, Int((Double(vw) * s / cw - 1e-6).rounded(.up))))
            let rows = min(availRows, max(1, Int((Double(vh) * s / ch - 1e-6).rounded(.up))))
            return (cols, rows)
        }
        let m = ViewChrome.measure(size: size, buttons: buttons, showControls: showControls,
                                   panelWidth: vw, panelHeight: vh, fit: fit)
        let s = min(Double(m.availCols) * cw / Double(vw), Double(m.availRows) * ch / Double(vh))
        let canvasWidth = max(vw, Int((Double(m.panelCols) * cw / s).rounded()))
        let canvasHeight = max(vh, Int((Double(m.panelRows) * ch / s).rounded()))
        // Terminal pixels per canvas pixel
        let tx = Double(m.panelCols) * cw / Double(canvasWidth), ty = Double(m.panelRows) * ch / Double(canvasHeight)
        let placement = Placement(
            x: Double(m.panelCol) * cw + Double((canvasWidth - vw) / 2) * tx,
            y: Double(m.panelRow) * ch + Double((canvasHeight - vh) / 2) * ty,
            width: Double(vw) * tx, height: Double(vh) * ty, panelWidth: vw, panelHeight: vh)
        return Layout(size: size, canvasWidth: canvasWidth, canvasHeight: canvasHeight, columns: m.panelCols,
                      rows: m.panelRows, column: m.panelCol, row: m.panelRow, hitboxes: m.hitboxes,
                      hintRow: m.hintRow, showControls: showControls,
                      viewLayout: ViewLayout(panel: placement, buttons: m.hitboxes))
    }

    /// BGRX frame into the middle of the RGBA canvas, masked.
    private func fill(_ frame: VNCClient.Frame, _ l: Layout) {
        let (vw, vh) = (frame.width, frame.height)
        let ox = (l.canvasWidth - vw) / 2, oy = (l.canvasHeight - vh) / 2
        frame.pixels.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            mask.withUnsafeBufferPointer { m in
                canvas.withUnsafeMutableBufferPointer { dst in
                    for y in 0..<vh {
                        var s = y * vw * 4, d = ((y + oy) * l.canvasWidth + ox) * 4, k = y * vw
                        for _ in 0..<vw {
                            dst[d] = src[s + 2]
                            dst[d + 1] = src[s + 1]
                            dst[d + 2] = src[s]
                            dst[d + 3] = m[k]
                            s += 4
                            d += 4
                            k += 1
                        }
                    }
                }
            }
        }
    }

    private func encodeDirect(_ keys: String) {
        let payload = Data(canvas).base64EncodedData()
        var offset = 0
        repeat {
            let end = min(offset + Self.chunk, payload.count)
            let more = end < payload.count ? 1 : 0
            out.append(offset == 0 ? "\u{1B}_G\(keys),m=\(more);" : "\u{1B}_Gm=\(more);")
            out.append(contentsOf: payload[offset..<end])
            out.append("\u{1B}\\")
            offset = end
        } while offset < payload.count
    }

    private func encodeSharedMemory(_ keys: String) -> Bool {
        shmSequence &+= 1
        // macOS limits shm names to 31 bytes
        let name = "/mirage.\(ProcessInfo.processInfo.processIdentifier).\(shmSequence)"
        guard mirage_shm_write(name, canvas, canvas.count) == 0 else {
            sharedMemory = false
            return false
        }
        // The terminal unlinks the object once it has read it
        out.append("\u{1B}_G\(keys),t=s,S=\(canvas.count);\(Data(name.utf8).base64EncodedString())\u{1B}\\")
        return true
    }
}

// MARK: Half blocks

/// Draws frames with upper and lower half blocks in 24-bit colour, two
/// pixels per cell, for terminals without kitty graphics. Only cells that
/// changed are redrawn.
final class BlockRenderer: ScreenRenderer, @unchecked Sendable {
    private struct Layout: Equatable {
        var size: Terminal.Size
        /// Picture size in cells and half cells
        var columns: Int
        var halfRows: Int
        var column: Int
        /// First row, in half cells (even)
        var halfRow: Int
        var hitboxes: [ButtonHitbox]
        var hintRow: Int?
        var showControls: Bool
        var viewLayout: ViewLayout
    }

    /// Transparent pixel: the terminal's background shows
    private static let clear = UInt32.max

    private let terminal: Terminal
    private let screen: DeviceProfile.Screen?
    private let buttons: [ViewButton]
    private var layout: Layout?
    private var lastPressed: Set<String> = []
    private var mask: [UInt8] = []
    private var pixels: [UInt32] = []
    /// Top and bottom colour of each cell on screen
    private var cells: [UInt32] = []
    private var out: [UInt8] = []

    init(_ terminal: Terminal, screen: DeviceProfile.Screen?, buttons: [ViewButton]) {
        self.terminal = terminal
        self.screen = screen
        self.buttons = buttons
    }

    func draw(_ frame: VNCClient.Frame, in size: Terminal.Size, fresh: Bool, pressed: Set<String>,
              showControls: Bool) -> ViewLayout? {
        let (vw, vh) = (frame.width, frame.height)
        guard vw > 0, vh > 0, frame.pixels.count >= vw * vh * 4 else { return nil }
        let l = Self.layout(size, vw, vh, buttons: buttons, showControls: showControls)
        let moved = layout != l
        let chromeChanged = moved || pressed != lastPressed
        guard fresh || chromeChanged else { return nil }

        out.removeAll(keepingCapacity: true)
        out.append("\u{1B}[?2026h\u{1B}[0m")
        if moved { out.append("\u{1B}[2J") }

        if fresh || moved {
            if mask.count != vw * vh { mask = panelMask(width: vw, height: vh, screen: screen) }
            sample(frame, l)

            let rows = (l.halfRows + 1) / 2
            if moved { cells = [UInt32](repeating: 0, count: rows * l.columns * 2) }
            var fg: UInt32?
            var bg = Self.clear
            var cursor: (row: Int, column: Int)?
            for r in 0..<rows {
                for c in 0..<l.columns {
                    let top = pixels[2 * r * l.columns + c]
                    let bottom = 2 * r + 1 < l.halfRows ? pixels[(2 * r + 1) * l.columns + c] : Self.clear
                    let i = (r * l.columns + c) * 2
                    if !moved && cells[i] == top && cells[i + 1] == bottom { continue }
                    cells[i] = top
                    cells[i + 1] = bottom

                    let row = l.halfRow / 2 + r, column = l.column + c
                    if cursor?.row != row || cursor?.column != column { out.append("\u{1B}[\(row + 1);\(column + 1)H") }
                    let glyph: String, wantFg: UInt32?, wantBg: UInt32
                    switch (top == Self.clear, bottom == Self.clear) {
                    case (true, true): (glyph, wantFg, wantBg) = (" ", nil, Self.clear)
                    case (false, true): (glyph, wantFg, wantBg) = ("▀", top, Self.clear)
                    case (true, false): (glyph, wantFg, wantBg) = ("▄", bottom, Self.clear)
                    case (false, false): (glyph, wantFg, wantBg) = top == bottom ? (" ", nil, top) : ("▀", top, bottom)
                    }
                    if let wantFg, wantFg != fg {
                        out.append("\u{1B}[38;2;\(wantFg >> 16);\(wantFg >> 8 & 0xFF);\(wantFg & 0xFF)m")
                        fg = wantFg
                    }
                    if wantBg != bg {
                        out.append(wantBg == Self.clear ? "\u{1B}[49m"
                            : "\u{1B}[48;2;\(wantBg >> 16);\(wantBg >> 8 & 0xFF);\(wantBg & 0xFF)m")
                        bg = wantBg
                    }
                    out.append(glyph)
                    cursor = (row, column + 1)
                }
            }
        }
        if chromeChanged {
            ViewChrome.drawOverlay(into: &out, size: size, hitboxes: l.hitboxes, hintRow: l.hintRow,
                                   buttons: buttons, pressed: pressed)
        }
        out.append("\u{1B}[0m\u{1B}[?2026l")
        terminal.write(out)

        layout = l
        lastPressed = pressed
        return moved ? l.viewLayout : nil
    }

    /// Fits the panel alongside any hardware button chrome, centered; a half cell is one pixel.
    private static func layout(_ size: Terminal.Size, _ vw: Int, _ vh: Int, buttons: [ViewButton],
                               showControls: Bool) -> Layout {
        let cw = Double(size.cellWidth), ch = Double(size.cellHeight)
        func halfFit(_ availCols: Int, _ availRows: Int) -> (cols: Int, halfRows: Int) {
            let s = min(Double(availCols) * cw / Double(vw), Double(availRows) * ch / Double(vh))
            let cols = min(availCols, max(1, Int((Double(vw) * s / cw).rounded())))
            let halfRows = min(availRows * 2, max(1, Int((Double(vh) * s * 2 / ch).rounded())))
            return (cols, halfRows)
        }
        let m = ViewChrome.measure(size: size, buttons: buttons, showControls: showControls,
                                   panelWidth: vw, panelHeight: vh) { availCols, availRows in
            let r = halfFit(availCols, availRows)
            return (r.cols, (r.halfRows + 1) / 2)
        }
        let halfRows = halfFit(m.availCols, m.availRows).halfRows
        let halfRow = m.panelRow * 2
        let placement = Placement(x: Double(m.panelCol) * cw, y: Double(halfRow) * ch / 2,
                                  width: Double(m.panelCols) * cw, height: Double(halfRows) * ch / 2,
                                  panelWidth: vw, panelHeight: vh)
        return Layout(size: size, columns: m.panelCols, halfRows: halfRows, column: m.panelCol, halfRow: halfRow,
                      hitboxes: m.hitboxes, hintRow: m.hintRow, showControls: showControls,
                      viewLayout: ViewLayout(panel: placement, buttons: m.hitboxes))
    }

    /// Box-filters the frame down to one colour per half cell; mostly masked
    /// boxes are transparent.
    private func sample(_ frame: VNCClient.Frame, _ l: Layout) {
        let (vw, vh) = (frame.width, frame.height)
        let (w, h) = (l.columns, l.halfRows)
        if pixels.count != w * h { pixels = [UInt32](repeating: Self.clear, count: w * h) }
        frame.pixels.withUnsafeBytes { src in
            mask.withUnsafeBufferPointer { m in
                pixels.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<h {
                        let y0 = j * vh / h, y1 = max(y0 + 1, (j + 1) * vh / h)
                        for i in 0..<w {
                            let x0 = i * vw / w, x1 = max(x0 + 1, (i + 1) * vw / w)
                            var r = 0, g = 0, b = 0, a = 0
                            for y in y0..<y1 {
                                var k = y * vw + x0
                                for _ in x0..<x1 {
                                    let weight = Int(m[k]), p = k * 4
                                    b += Int(src[p]) * weight
                                    g += Int(src[p + 1]) * weight
                                    r += Int(src[p + 2]) * weight
                                    a += weight
                                    k += 1
                                }
                            }
                            let area = (x1 - x0) * (y1 - y0)
                            dst[j * w + i] = a * 2 < area * 255 ? Self.clear
                                : UInt32(r / a) << 16 | UInt32(g / a) << 8 | UInt32(b / a)
                        }
                    }
                }
            }
        }
    }
}
