import Foundation
import MirageKit
import SwiftCrossUI

#if os(Windows)
import UWP
import WinAppSDK
import WinSDK
import WinUI
import WinUIBackend
import WindowsFoundation
#endif

// MARK: - Clipboard

@MainActor
enum PlatformClipboard {
    static func copy(_ text: String) {
        #if os(Windows)
        guard OpenClipboard(nil) else { return }
        defer { CloseClipboard() }
        _ = EmptyClipboard()
        let utf16 = Array(text.utf16) + [0]
        let byteCount = utf16.count * MemoryLayout<UInt16>.stride
        guard let hMem = GlobalAlloc(UINT(GMEM_MOVEABLE), SIZE_T(byteCount)) else { return }
        guard let dest = GlobalLock(hMem) else {
            GlobalFree(hMem)
            return
        }
        utf16.withUnsafeBytes { src in
            if let base = src.baseAddress {
                memcpy(dest, base, byteCount)
            }
        }
        GlobalUnlock(hMem)
        if SetClipboardData(UINT(CF_UNICODETEXT), hMem) == nil {
            GlobalFree(hMem)
        }
        #elseif os(macOS)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        p.standardInput = pipe
        if (try? p.run()) != nil {
            pipe.fileHandleForWriting.write(Data(text.utf8))
            try? pipe.fileHandleForWriting.close()
        }
        #endif
    }
}

// MARK: - Native WinUI Styling & Window Modifiers

extension SwiftCrossUI.Button {
    /// Applies WinUI 3's built-in `AccentButtonStyle` and clears SwiftCrossUI's
    /// local TextBlock foreground override so WinUI natively renders crisp
    /// `TextOnAccentFillColorPrimaryBrush` across Light, Dark, Hover, Pressed,
    /// and Disabled states.
    @ViewBuilder
    func winUIAccentButton() -> some View {
        #if os(Windows)
        self.inspect([.onCreate, .afterUpdate]) { button in
            if let style = WinUI.Application.current?.resources?.lookup("AccentButtonStyle") as? WinUI.Style {
                if button.style !== style {
                    button.style = style
                }
                // Preserve SwiftCrossUI's zero-padding layout measurement contract.
                button.padding = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)
            }
            try? button.clearValue(WinUI.Control.foregroundProperty)
            clearLocalTextForeground(in: button.content)
        }
        #else
        self
        #endif
    }
}

#if os(Windows)
@MainActor
private func clearLocalTextForeground(in object: Any?) {
    guard let object else { return }
    if let tb = object as? WinUI.TextBlock {
        try? tb.clearValue(WinUI.TextBlock.foregroundProperty)
    } else if let panel = object as? WinUI.Panel {
        let children = panel.children
        let count = children?.size ?? 0
        for i in 0..<count {
            clearLocalTextForeground(in: children?.getAt(i))
        }
    } else if let border = object as? WinUI.Border {
        clearLocalTextForeground(in: border.child)
    } else if let contentControl = object as? WinUI.ContentControl {
        clearLocalTextForeground(in: contentControl.content)
    }
}
#endif

extension View {
    /// Sets the native window icon (both taskbar/Alt-Tab and immersive title bar).
    func mirageNativeWindow() -> some View {
        #if os(Windows)
        inspectWindow { window in
            if let icon = Bundle.module.url(forResource: "Mirage", withExtension: "ico") {
                if let appWindow = window.appWindow {
                    try? appWindow.setIcon(icon.path)
                }
                if let customWindow = window as? CustomWindow {
                    customWindow.setTitleBarIcon(url: icon)
                }
            }
        }
        #else
        self
        #endif
    }
}

// MARK: - WinUI Native View Helpers

#if os(Windows)
@MainActor
private final class ScrollViewerAnchorBox {
    weak var scrollViewer: WinUI.ScrollViewer?
}

@MainActor
private final class TextBoxCommandBridge {
    var onUp: () -> Void
    var onDown: () -> Void
    var onTab: () -> Void

    init(onUp: @escaping () -> Void, onDown: @escaping () -> Void, onTab: @escaping () -> Void) {
        self.onUp = onUp
        self.onDown = onDown
        self.onTab = onTab
    }
}

@MainActor
private final class WindowCloseBridge {
    var shouldCancelClose: () -> Bool

    init(shouldCancelClose: @escaping () -> Bool) {
        self.shouldCancelClose = shouldCancelClose
    }
}

@MainActor
private final class DoubleTapBridge {
    var action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }
}

@MainActor
private final class ContextMenuBridge {
    var onOpen: (@MainActor () -> Void)?
    var items: @MainActor () -> [MirageContextMenuItem]
    var activeFlyout: WinUI.MenuFlyout?

    init(
        onOpen: (@MainActor () -> Void)?,
        items: @escaping @MainActor () -> [MirageContextMenuItem]
    ) {
        self.onOpen = onOpen
        self.items = items
    }
}
#endif

extension SwiftCrossUI.ScrollView {
    /// Scrolls to the bottom whenever `trigger` changes and `enabled` is true.
    @ViewBuilder
    func mirageAutoScroll<T: Equatable>(trigger: T, enabled: Bool) -> some View {
        #if os(Windows)
        AutoScrollWrapper(content: self, trigger: trigger, enabled: enabled)
        #else
        self
        #endif
    }

    /// Prevents WinUI `ScrollViewer` from unexpectedly jumping/scrolling when a
    /// child button or interactive control receives focus.
    @ViewBuilder
    func mirageDisableFocusScroll() -> some View {
        #if os(Windows)
        self.inspect([.onCreate, .afterUpdate]) { scrollViewer in
            scrollViewer.bringIntoViewOnFocusChange = false
        }
        #else
        self
        #endif
    }
}

#if os(Windows)
private struct AutoScrollWrapper<Content: View, T: Equatable>: View {
    let content: SwiftCrossUI.ScrollView<Content>
    let trigger: T
    let enabled: Bool
    @State var box = ScrollViewerAnchorBox()

    var body: some View {
        content
            .inspect(.onCreate) { sv in
                box.scrollViewer = sv
                if enabled {
                    scrollToBottom(sv)
                }
            }
            .onChange(of: trigger) {
                guard enabled, let sv = box.scrollViewer else { return }
                scrollToBottom(sv)
            }
            .onChange(of: enabled) {
                guard enabled, let sv = box.scrollViewer else { return }
                scrollToBottom(sv)
            }
    }

    private func scrollToBottom(_ sv: WinUI.ScrollViewer) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 25_000_000)
            _ = try? sv.changeView(nil, sv.scrollableHeight, nil, true)
        }
    }
}
#endif

extension TextField {
    /// Handles Up / Down arrow (command history) and Tab (completion) on Windows.
    @ViewBuilder
    func mirageCommandKeys(
        onUp: @escaping @MainActor () -> Void,
        onDown: @escaping @MainActor () -> Void,
        onTab: @escaping @MainActor () -> Void
    ) -> some View {
        #if os(Windows)
        CommandKeyWrapper(field: self, onUp: onUp, onDown: onDown, onTab: onTab)
        #else
        self
        #endif
    }
}

#if os(Windows)
private struct CommandKeyWrapper: View {
    let field: TextField
    let onUp: @MainActor () -> Void
    let onDown: @MainActor () -> Void
    let onTab: @MainActor () -> Void
    @State var bridge: TextBoxCommandBridge?

    var body: some View {
        field.inspect([.onCreate, .afterUpdate]) { tb in
            if let existing = bridge {
                existing.onUp = onUp
                existing.onDown = onDown
                existing.onTab = onTab
                return
            }
            let b = TextBoxCommandBridge(onUp: onUp, onDown: onDown, onTab: onTab)
            bridge = b
            tb.previewKeyDown.addHandler { [weak b] _, args in
                guard let b, let args else { return }
                switch args.key {
                case .up:
                    args.handled = true
                    b.onUp()
                case .down:
                    args.handled = true
                    b.onDown()
                case .tab:
                    args.handled = true
                    b.onTab()
                default:
                    break
                }
            }
        }
    }
}
#endif

enum MirageContextMenuItem {
    case action(String, enabled: Bool = true, handler: @MainActor () -> Void)
    case separator
}

extension View {
    /// Attaches a double-click handler to this view on Windows.
    @ViewBuilder
    func mirageDoubleClick(_ action: @escaping @MainActor () -> Void) -> some View {
        #if os(Windows)
        DoubleClickWrapper(content: self, action: action)
        #else
        self
        #endif
    }

    /// Attaches a native WinUI 3 `MenuFlyout` right-click context menu on Windows.
    @ViewBuilder
    func mirageContextMenu(
        onOpen: (@MainActor () -> Void)? = nil,
        items: @escaping @MainActor () -> [MirageContextMenuItem]
    ) -> some View {
        #if os(Windows)
        ContextMenuWrapper(content: self, onOpen: onOpen, items: items)
        #else
        self
        #endif
    }

    /// Intercepts native window close on Windows; return `true` to cancel closing.
    @ViewBuilder
    func mirageWindowClosing(shouldCancel: @escaping @MainActor () -> Bool) -> some View {
        #if os(Windows)
        WindowCloseWrapper(content: self, shouldCancel: shouldCancel)
        #else
        self
        #endif
    }
}

#if os(Windows)
private struct DoubleClickWrapper<Content: View>: View {
    let content: Content
    let action: @MainActor () -> Void
    @State var bridge: DoubleTapBridge?

    var body: some View {
        content.inspect([.onCreate, .afterUpdate]) { element in
            if let existing = bridge {
                existing.action = action
                return
            }
            let b = DoubleTapBridge(action: action)
            bridge = b
            element.doubleTapped.addHandler { [weak b] _, _ in
                b?.action()
            }
        }
    }
}

private struct ContextMenuWrapper<Content: View>: View {
    let content: Content
    let onOpen: (@MainActor () -> Void)?
    let items: @MainActor () -> [MirageContextMenuItem]
    @State var bridge: ContextMenuBridge?

    var body: some View {
        content.inspect([.onCreate, .afterUpdate]) { element in
            if let panel = element as? WinUI.Panel, panel.background == nil {
                // Transparent SolidColorBrush makes empty row whitespace hit-testable for RightTapped.
                panel.background = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))
            }
            if let existing = bridge {
                existing.onOpen = onOpen
                existing.items = items
                return
            }
            let b = ContextMenuBridge(onOpen: onOpen, items: items)
            bridge = b
            element.rightTapped.addHandler { [weak b, weak element] _, args in
                guard let b, let element, let args else { return }
                MainActor.assumeIsolated {
                    b.onOpen?()
                    let menuItems = b.items()
                    guard !menuItems.isEmpty else { return }

                    let flyout = WinUI.MenuFlyout()
                    for entry in menuItems {
                        switch entry {
                        case let .action(title, enabled, handler):
                            let item = WinUI.MenuFlyoutItem()
                            item.text = title
                            item.isEnabled = enabled
                            item.click.addHandler { _, _ in
                                MainActor.assumeIsolated { handler() }
                            }
                            flyout.items.append(item)
                        case .separator:
                            flyout.items.append(WinUI.MenuFlyoutSeparator())
                        }
                    }
                    b.activeFlyout = flyout
                    if let point = try? args.getPosition(element) {
                        try? flyout.showAt(element, point)
                    } else {
                        try? flyout.showAt(element)
                    }
                    args.handled = true
                }
            }
        }
    }
}

private struct WindowCloseWrapper<Content: View>: View {
    let content: Content
    let shouldCancel: @MainActor () -> Bool
    @State var bridge: WindowCloseBridge?

    var body: some View {
        content.inspectWindow { window in
            if let existing = bridge {
                existing.shouldCancelClose = shouldCancel
                return
            }
            guard let appWindow = window.appWindow else { return }
            let b = WindowCloseBridge(shouldCancelClose: shouldCancel)
            bridge = b
            appWindow.closing.addHandler { [weak b] _, args in
                guard let b, let args else { return }
                if b.shouldCancelClose() {
                    args.cancel = true
                }
            }
        }
    }
}

/// Native WinUI.Button subclass that fires `onHold(true)` on press and
/// `onHold(false)` on release / capture-loss, preserving full WinUI Fluent
/// hover, pressed, focus, and disabled visuals.
final class NativeHoldWinUIButton: WinUI.Button {
    var onHold: (@MainActor (Bool) -> Void)?
    private var isHoldingDown = false

    override func onPointerPressed(_ e: PointerRoutedEventArgs!) throws {
        try super.onPointerPressed(e)
        guard isEnabled, !isHoldingDown else { return }
        isHoldingDown = true
        MainActor.assumeIsolated { onHold?(true) }
    }

    override func onPointerReleased(_ e: PointerRoutedEventArgs!) throws {
        try super.onPointerReleased(e)
        releaseHoldIfNeeded()
    }

    override func onPointerCaptureLost(_ e: PointerRoutedEventArgs!) throws {
        try super.onPointerCaptureLost(e)
        releaseHoldIfNeeded()
    }

    override func onLostFocus(_ e: RoutedEventArgs!) throws {
        try super.onLostFocus(e)
        releaseHoldIfNeeded()
    }

    func releaseHoldIfNeeded() {
        guard isHoldingDown else { return }
        isHoldingDown = false
        MainActor.assumeIsolated { onHold?(false) }
    }
}

/// Native WinUI press-and-hold button for device hardware keys (Crown / Side Button).
struct HoldHardwareButton: WinUIElementRepresentable {
    let title: String
    let shortcutHint: String?
    let enabled: Bool
    let onPress: @MainActor (Bool) -> Void

    @MainActor
    final class Coordinator {
        var titleBlock: WinUI.TextBlock?
        var hintBlock: WinUI.TextBlock?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> NativeHoldWinUIButton {
        let button = NativeHoldWinUIButton()
        button.horizontalContentAlignment = .center
        button.verticalContentAlignment = .center
        button.padding = WinUI.Thickness(left: 10, top: 6, right: 10, bottom: 6)

        let stack = WinUI.StackPanel()
        stack.orientation = .vertical
        stack.spacing = 1
        stack.horizontalAlignment = .center

        let titleBlock = WinUI.TextBlock()
        titleBlock.text = title
        titleBlock.fontSize = 12
        titleBlock.horizontalAlignment = .center
        stack.children.append(titleBlock)

        let hintBlock = WinUI.TextBlock()
        hintBlock.text = shortcutHint ?? ""
        hintBlock.fontSize = 10
        hintBlock.opacity = 0.65
        hintBlock.horizontalAlignment = .center
        hintBlock.visibility = shortcutHint == nil ? .collapsed : .visible
        stack.children.append(hintBlock)

        button.content = stack
        button.isEnabled = enabled
        button.onHold = onPress

        context.coordinator.titleBlock = titleBlock
        context.coordinator.hintBlock = hintBlock
        return button
    }

    func updateWinUIElement(_ button: NativeHoldWinUIButton, context: Context) {
        button.isEnabled = enabled
        button.onHold = onPress
        if !enabled { button.releaseHoldIfNeeded() }
        context.coordinator.titleBlock?.text = title
        context.coordinator.hintBlock?.text = shortcutHint ?? ""
        context.coordinator.hintBlock?.visibility = shortcutHint == nil ? .collapsed : .visible
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: NativeHoldWinUIButton, context: Context) -> ViewSize {
        ViewSize(104, shortcutHint == nil ? 38 : 48)
    }

    static func dismantleWinUIElement(_ button: NativeHoldWinUIButton, coordinator: Coordinator) {
        button.releaseHoldIfNeeded()
    }
}

/// Native WinUI 3 NavigationView-style sidebar item: subtle borderless
/// `WinUI.Button` with a 16px Segoe Fluent Icon and left-aligned label.
struct WinUINavItem: WinUIElementRepresentable {
    let glyph: String
    let title: String
    let action: @MainActor () -> Void

    @MainActor
    final class Coordinator {
        var action: (@MainActor () -> Void)?
        var glyphBlock: WinUI.TextBlock?
        var labelBlock: WinUI.TextBlock?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.Button {
        let button = WinUI.Button()
        button.horizontalAlignment = .stretch
        button.horizontalContentAlignment = .left
        button.verticalContentAlignment = .center
        button.padding = WinUI.Thickness(left: 11, top: 7, right: 11, bottom: 7)
        button.cornerRadius = WinUI.CornerRadius(topLeft: 5, topRight: 5, bottomRight: 5, bottomLeft: 5)
        button.borderThickness = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)

        let transparent = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))
        button.background = transparent
        button.borderBrush = transparent
        if let resources = button.resources {
            _ = resources.insert("ButtonBorderBrushPointerOver", transparent)
            _ = resources.insert("ButtonBorderBrushPressed", transparent)
        }

        let row = WinUI.StackPanel()
        row.orientation = .horizontal
        row.spacing = 12
        row.verticalAlignment = .center

        let glyphBlock = WinUI.TextBlock()
        glyphBlock.text = glyph
        glyphBlock.fontFamily = WinUI.FontFamily("Segoe Fluent Icons")
        glyphBlock.fontSize = 15
        glyphBlock.verticalAlignment = .center
        row.children.append(glyphBlock)

        let labelBlock = WinUI.TextBlock()
        labelBlock.text = title
        labelBlock.fontSize = 13.5
        labelBlock.verticalAlignment = .center
        row.children.append(labelBlock)

        button.content = row

        let c = context.coordinator
        c.action = action
        c.glyphBlock = glyphBlock
        c.labelBlock = labelBlock

        button.click.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.action?() }
        }
        return button
    }

    func updateWinUIElement(_ button: WinUI.Button, context: Context) {
        let c = context.coordinator
        c.action = action
        c.glyphBlock?.text = glyph
        c.labelBlock?.text = title
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Button, context: Context) -> ViewSize {
        let width = (proposal.width?.isFinite == true) ? max(160.0, proposal.width!) : 240.0
        return ViewSize(width, 36.0)
    }

    static func dismantleWinUIElement(_ button: WinUI.Button, coordinator: Coordinator) {
        coordinator.action = nil
    }
}

/// Native WinUI 3 card / floating bar background (`WinUI.Border` with true
/// anti-aliased `CornerRadius`, 1px theme-aware hairline border, and Fluent fill).
enum WinUICardStyle {
    case card
    case floating
}

struct WinUICardBackground: WinUIElementRepresentable {
    var style: WinUICardStyle = .card
    var cornerRadius: Double = 8

    @MainActor
    final class Coordinator {
        var style: WinUICardStyle = .card
        weak var border: WinUI.Border?

        func applyTheme() {
            guard let border else { return }
            let isDark = border.actualTheme == .dark
            let fill: UWP.Color
            let stroke: UWP.Color
            switch style {
            case .card:
                // Matches WinUI 3 CardBackgroundFillColorDefaultBrush / CardStrokeColorDefaultBrush
                fill = isDark
                    ? UWP.Color(a: 15, r: 255, g: 255, b: 255)
                    : UWP.Color(a: 190, r: 255, g: 255, b: 255)
                stroke = isDark
                    ? UWP.Color(a: 20, r: 255, g: 255, b: 255)
                    : UWP.Color(a: 18, r: 0, g: 0, b: 0)
            case .floating:
                fill = isDark
                    ? UWP.Color(a: 235, r: 38, g: 38, b: 38)
                    : UWP.Color(a: 242, r: 250, g: 250, b: 250)
                stroke = isDark
                    ? UWP.Color(a: 32, r: 255, g: 255, b: 255)
                    : UWP.Color(a: 26, r: 0, g: 0, b: 0)
            }
            border.background = WinUI.SolidColorBrush(fill)
            border.borderBrush = WinUI.SolidColorBrush(stroke)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.Border {
        let border = WinUI.Border()
        border.cornerRadius = WinUI.CornerRadius(
            topLeft: cornerRadius, topRight: cornerRadius,
            bottomRight: cornerRadius, bottomLeft: cornerRadius
        )
        border.borderThickness = WinUI.Thickness(left: 1, top: 1, right: 1, bottom: 1)
        border.horizontalAlignment = .stretch
        border.verticalAlignment = .stretch
        border.isHitTestVisible = false

        let c = context.coordinator
        c.style = style
        c.border = border
        c.applyTheme()
        border.loaded.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.applyTheme() }
        }
        border.actualThemeChanged.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.applyTheme() }
        }
        return border
    }

    func updateWinUIElement(_ border: WinUI.Border, context: Context) {
        border.cornerRadius = WinUI.CornerRadius(
            topLeft: cornerRadius, topRight: cornerRadius,
            bottomRight: cornerRadius, bottomLeft: cornerRadius
        )
        context.coordinator.style = style
        context.coordinator.applyTheme()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Border, context: Context) -> ViewSize {
        let w = (proposal.width?.isFinite == true) ? max(1.0, proposal.width!) : 10.0
        let h = (proposal.height?.isFinite == true) ? max(1.0, proposal.height!) : 10.0
        return ViewSize(w, h)
    }
}

/// Native Segoe Fluent Icons glyph (`WinUI.TextBlock`).
struct WinUIGlyphIcon: WinUIElementRepresentable {
    let glyph: String
    var size: Double = 16
    var opacity: Double = 1.0

    func makeWinUIElement(context: Context) -> WinUI.TextBlock {
        let tb = WinUI.TextBlock()
        tb.text = glyph
        tb.fontFamily = WinUI.FontFamily("Segoe Fluent Icons")
        tb.fontSize = size
        tb.opacity = opacity
        tb.horizontalAlignment = .center
        tb.verticalAlignment = .center
        tb.isHitTestVisible = false
        return tb
    }

    func updateWinUIElement(_ tb: WinUI.TextBlock, context: Context) {
        tb.text = glyph
        tb.fontSize = size
        tb.opacity = opacity
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.TextBlock, context: Context) -> ViewSize {
        let s = max(12.0, size + 2.0)
        return ViewSize(s, s)
    }
}

/// Compact native borderless WinUI 3 icon button (`Segoe Fluent Icons` glyph,
/// transparent resting state with native Fluent hover/pressed highlight).
struct WinUIIconButton: WinUIElementRepresentable {
    let glyph: String
    var glyphSize: Double = 13
    var buttonSize: Double = 26
    var enabled: Bool = true
    let action: @MainActor () -> Void

    @MainActor
    final class Coordinator {
        var action: (@MainActor () -> Void)?
        var glyphBlock: WinUI.TextBlock?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.Button {
        let button = WinUI.Button()
        button.isEnabled = enabled
        button.padding = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)
        button.minWidth = buttonSize
        button.minHeight = buttonSize
        button.horizontalContentAlignment = .center
        button.verticalContentAlignment = .center
        button.cornerRadius = WinUI.CornerRadius(topLeft: 4, topRight: 4, bottomRight: 4, bottomLeft: 4)
        button.borderThickness = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)

        let transparent = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))
        button.background = transparent
        button.borderBrush = transparent
        if let resources = button.resources {
            _ = resources.insert("ButtonBorderBrushPointerOver", transparent)
            _ = resources.insert("ButtonBorderBrushPressed", transparent)
        }

        let tb = WinUI.TextBlock()
        tb.text = glyph
        tb.fontFamily = WinUI.FontFamily("Segoe Fluent Icons")
        tb.fontSize = glyphSize
        tb.horizontalAlignment = .center
        tb.verticalAlignment = .center
        button.content = tb

        let c = context.coordinator
        c.action = action
        c.glyphBlock = tb
        button.click.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.action?() }
        }
        return button
    }

    func updateWinUIElement(_ button: WinUI.Button, context: Context) {
        button.isEnabled = enabled
        context.coordinator.action = action
        context.coordinator.glyphBlock?.text = glyph
        context.coordinator.glyphBlock?.fontSize = glyphSize
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Button, context: Context) -> ViewSize {
        ViewSize(buttonSize, buttonSize)
    }

    static func dismantleWinUIElement(_ button: WinUI.Button, coordinator: Coordinator) {
        coordinator.action = nil
    }
}

/// Draggable horizontal divider above the Console drawer (matching macOS `DrawerHandle`).
struct WinUIConsoleDragHandle: WinUIElementRepresentable {
    var height: SwiftCrossUI.Binding<Double>
    var minHeight: Double = 140
    var maxHeight: Double = 640

    @MainActor
    final class Coordinator {
        var getHeight: () -> Double = { 290 }
        var setHeight: (Double) -> Void = { _ in }
        var minHeight: Double = 140
        var maxHeight: Double = 640
        var dragging = false
        var startScreenY: Int32 = 0
        var startHeight: Double = 290
        var hovered = false
        weak var grid: WinUI.Grid?
        var line: WinUI.Border?
        var pill: WinUI.Border?

        func updateVisuals() {
            guard let grid else { return }
            let isDark = grid.actualTheme == .dark
            let lineColor = isDark
                ? UWP.Color(a: 26, r: 255, g: 255, b: 255)
                : UWP.Color(a: 22, r: 0, g: 0, b: 0)
            let pillAlpha: UInt8 = dragging ? 180 : (hovered ? 120 : 48)
            let pillColor = isDark
                ? UWP.Color(a: pillAlpha, r: 255, g: 255, b: 255)
                : UWP.Color(a: pillAlpha, r: 0, g: 0, b: 0)
            line?.background = WinUI.SolidColorBrush(lineColor)
            pill?.background = WinUI.SolidColorBrush(pillColor)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.Grid {
        let grid = WinUI.Grid()
        grid.horizontalAlignment = .stretch
        grid.height = 8
        grid.background = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))

        let line = WinUI.Border()
        line.height = 1
        line.horizontalAlignment = .stretch
        line.verticalAlignment = .center
        line.isHitTestVisible = false
        grid.children.append(line)

        let pill = WinUI.Border()
        pill.width = 36
        pill.height = 3
        pill.cornerRadius = WinUI.CornerRadius(topLeft: 1.5, topRight: 1.5, bottomRight: 1.5, bottomLeft: 1.5)
        pill.horizontalAlignment = .center
        pill.verticalAlignment = .center
        pill.isHitTestVisible = false
        grid.children.append(pill)

        let c = context.coordinator
        let binding = height
        c.getHeight = { binding.wrappedValue }
        c.setHeight = { binding.wrappedValue = $0 }
        c.minHeight = minHeight
        c.maxHeight = maxHeight
        c.grid = grid
        c.line = line
        c.pill = pill
        c.updateVisuals()

        grid.loaded.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.updateVisuals() }
        }
        grid.actualThemeChanged.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.updateVisuals() }
        }
        grid.pointerEntered.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated {
                c?.hovered = true
                c?.updateVisuals()
            }
        }
        grid.pointerExited.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated {
                c?.hovered = false
                c?.updateVisuals()
            }
        }
        grid.pointerPressed.addHandler { [weak c, weak grid] _, args in
            guard let c, let grid, let args else { return }
            MainActor.assumeIsolated {
                var pt = POINT()
                _ = GetCursorPos(&pt)
                c.dragging = true
                c.startScreenY = pt.y
                c.startHeight = c.getHeight()
                _ = try? grid.capturePointer(args.pointer)
                c.updateVisuals()
                args.handled = true
            }
        }
        grid.pointerMoved.addHandler { [weak c, weak grid] _, args in
            guard let c, let grid, c.dragging else { return }
            MainActor.assumeIsolated {
                var pt = POINT()
                _ = GetCursorPos(&pt)
                let scale = max(1.0, grid.xamlRoot?.rasterizationScale ?? 1.0)
                let dy = Double(pt.y - c.startScreenY) / scale
                let next = min(c.maxHeight, max(c.minHeight, (c.startHeight - dy).rounded()))
                if abs(next - c.getHeight()) >= 1.0 {
                    c.setHeight(next)
                }
                args?.handled = true
            }
        }
        grid.pointerReleased.addHandler { [weak c, weak grid] _, args in
            guard let c, let grid, c.dragging else { return }
            MainActor.assumeIsolated {
                c.dragging = false
                if let ptr = args?.pointer {
                    try? grid.releasePointerCapture(ptr)
                }
                c.updateVisuals()
                args?.handled = true
            }
        }
        grid.pointerCaptureLost.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated {
                c?.dragging = false
                c?.updateVisuals()
            }
        }
        return grid
    }

    func updateWinUIElement(_ grid: WinUI.Grid, context: Context) {
        let c = context.coordinator
        let binding = height
        c.getHeight = { binding.wrappedValue }
        c.setHeight = { binding.wrappedValue = $0 }
        c.minHeight = minHeight
        c.maxHeight = maxHeight
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Grid, context: Context) -> ViewSize {
        let w = (proposal.width?.isFinite == true) ? max(40.0, proposal.width!) : 300.0
        return ViewSize(w, 8.0)
    }

    static func dismantleWinUIElement(_ grid: WinUI.Grid, coordinator: Coordinator) {
        coordinator.line = nil
        coordinator.pill = nil
    }
}

/// Full-width equal-column segmented bar built from native WinUI `ToggleButton`s
/// inside a `WinUI.Grid` with star-sized columns.
struct WinUISegmentedBar: WinUIElementRepresentable {
    let labels: [String]
    let selectedIndex: Int
    let onSelect: @MainActor (Int) -> Void

    @MainActor
    final class Coordinator {
        var onSelect: (@MainActor (Int) -> Void)?
        var selectedIndex: Int = 0
        var buttons: [WinUI.ToggleButton] = []
        weak var grid: WinUI.Grid?

        func syncVisuals() {
            let isDark = (grid?.actualTheme ?? .dark) == .dark
            let checkedFg = isDark
                ? UWP.Color(a: 255, r: 0, g: 0, b: 0)
                : UWP.Color(a: 255, r: 255, g: 255, b: 255)
            let uncheckedFg = isDark
                ? UWP.Color(a: 255, r: 255, g: 255, b: 255)
                : UWP.Color(a: 255, r: 20, g: 20, b: 20)
            for (idx, btn) in buttons.enumerated() {
                let checked = (idx == selectedIndex)
                btn.isChecked = checked
                if let tb = btn.content as? WinUI.TextBlock {
                    tb.foreground = WinUI.SolidColorBrush(checked ? checkedFg : uncheckedFg)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWinUIElement(context: Context) -> WinUI.Grid {
        let grid = WinUI.Grid()
        grid.columnSpacing = 4
        grid.horizontalAlignment = .stretch

        let c = context.coordinator
        c.grid = grid
        c.onSelect = onSelect
        c.selectedIndex = selectedIndex
        c.buttons = []

        for (idx, title) in labels.enumerated() {
            let col = WinUI.ColumnDefinition()
            col.width = WinUI.GridLength(value: 1, gridUnitType: .star)
            grid.columnDefinitions.append(col)

            let btn = WinUI.ToggleButton()
            btn.horizontalAlignment = .stretch
            btn.verticalAlignment = .stretch
            btn.horizontalContentAlignment = .center
            btn.verticalContentAlignment = .center
            btn.padding = WinUI.Thickness(left: 6, top: 4, right: 6, bottom: 5)
            btn.cornerRadius = WinUI.CornerRadius(topLeft: 5, topRight: 5, bottomRight: 5, bottomLeft: 5)

            let tb = WinUI.TextBlock()
            tb.text = title
            tb.fontSize = 13
            tb.horizontalAlignment = .center
            tb.verticalAlignment = .center
            btn.content = tb

            btn.click.addHandler { [weak c] _, _ in
                MainActor.assumeIsolated {
                    guard let c else { return }
                    c.selectedIndex = idx
                    c.syncVisuals()
                    c.onSelect?(idx)
                }
            }

            grid.children.append(btn)
            WinUI.Grid.setColumn(btn, Int32(idx))
            c.buttons.append(btn)
        }

        c.syncVisuals()
        grid.loaded.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.syncVisuals() }
        }
        grid.actualThemeChanged.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.syncVisuals() }
        }
        return grid
    }

    func updateWinUIElement(_ grid: WinUI.Grid, context: Context) {
        let c = context.coordinator
        c.onSelect = onSelect
        c.selectedIndex = selectedIndex
        for (idx, title) in labels.enumerated() where idx < c.buttons.count {
            (c.buttons[idx].content as? WinUI.TextBlock)?.text = title
        }
        c.syncVisuals()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Grid, context: Context) -> ViewSize {
        let w = (proposal.width?.isFinite == true) ? max(160.0, proposal.width!) : 320.0
        return ViewSize(w, 32.0)
    }

    static func dismantleWinUIElement(_ grid: WinUI.Grid, coordinator: Coordinator) {
        coordinator.onSelect = nil
    }
}

/// Sleek Windows 11 Fluent floating capsule zoom bar (`−  60%  +  |  Compact  Fit  1:1`)
/// using borderless native WinUI buttons inside a translucent capsule `WinUI.Border`.
struct WinUIFloatingZoomBar: WinUIElementRepresentable {
    let percent: Int
    /// 0 = Compact, 1 = Fit, 2 = 1:1, nil = custom scale.
    let activePreset: Int?
    let onZoomOut: @MainActor () -> Void
    let onZoomIn: @MainActor () -> Void
    let onSelectPreset: @MainActor (Int) -> Void

    @MainActor
    final class Coordinator {
        var activePreset: Int? = 0
        var onZoomOut: (@MainActor () -> Void)?
        var onZoomIn: (@MainActor () -> Void)?
        var onSelectPreset: (@MainActor (Int) -> Void)?
        weak var capsule: WinUI.Border?
        var percentLabel: WinUI.TextBlock?
        var divider: WinUI.Border?
        var iconLabels: [WinUI.TextBlock] = []
        var presetButtons: [WinUI.Button] = []
        var presetLabels: [WinUI.TextBlock] = []

        func applyTheme() {
            guard let capsule else { return }
            let isDark = capsule.actualTheme == .dark

            let pillBg = isDark
                ? UWP.Color(a: 224, r: 32, g: 32, b: 32)
                : UWP.Color(a: 238, r: 250, g: 250, b: 250)
            let pillStroke = isDark
                ? UWP.Color(a: 34, r: 255, g: 255, b: 255)
                : UWP.Color(a: 26, r: 0, g: 0, b: 0)
            let primaryFg = isDark
                ? UWP.Color(a: 245, r: 255, g: 255, b: 255)
                : UWP.Color(a: 240, r: 20, g: 20, b: 20)
            let mutedFg = isDark
                ? UWP.Color(a: 175, r: 255, g: 255, b: 255)
                : UWP.Color(a: 165, r: 0, g: 0, b: 0)
            let sepColor = isDark
                ? UWP.Color(a: 38, r: 255, g: 255, b: 255)
                : UWP.Color(a: 30, r: 0, g: 0, b: 0)
            let selectedBg = isDark
                ? UWP.Color(a: 34, r: 255, g: 255, b: 255)
                : UWP.Color(a: 22, r: 0, g: 0, b: 0)
            let transparent = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))

            capsule.background = WinUI.SolidColorBrush(pillBg)
            capsule.borderBrush = WinUI.SolidColorBrush(pillStroke)
            percentLabel?.foreground = WinUI.SolidColorBrush(mutedFg)
            divider?.background = WinUI.SolidColorBrush(sepColor)
            for tb in iconLabels {
                tb.foreground = WinUI.SolidColorBrush(primaryFg)
            }
            for (idx, btn) in presetButtons.enumerated() {
                let selected = (activePreset == idx)
                btn.background = selected ? WinUI.SolidColorBrush(selectedBg) : transparent
                if idx < presetLabels.count {
                    presetLabels[idx].foreground = WinUI.SolidColorBrush(selected ? primaryFg : mutedFg)
                    presetLabels[idx].fontWeight = UWP.FontWeight(weight: selected ? 600 : 400)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private static func makeBorderlessButton(cornerRadius: Double) -> WinUI.Button {
        let btn = WinUI.Button()
        btn.borderThickness = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)
        btn.cornerRadius = WinUI.CornerRadius(
            topLeft: cornerRadius, topRight: cornerRadius,
            bottomRight: cornerRadius, bottomLeft: cornerRadius
        )
        let transparent = WinUI.SolidColorBrush(UWP.Color(a: 0, r: 0, g: 0, b: 0))
        btn.background = transparent
        btn.borderBrush = transparent
        if let resources = btn.resources {
            _ = resources.insert("ButtonBorderBrushPointerOver", transparent)
            _ = resources.insert("ButtonBorderBrushPressed", transparent)
        }
        return btn
    }

    func makeWinUIElement(context: Context) -> WinUI.Border {
        let capsule = WinUI.Border()
        capsule.cornerRadius = WinUI.CornerRadius(topLeft: 17, topRight: 17, bottomRight: 17, bottomLeft: 17)
        capsule.borderThickness = WinUI.Thickness(left: 1, top: 1, right: 1, bottom: 1)
        capsule.padding = WinUI.Thickness(left: 5, top: 3, right: 5, bottom: 3)

        let row = WinUI.StackPanel()
        row.orientation = .horizontal
        row.spacing = 2
        row.verticalAlignment = .center

        let c = context.coordinator
        c.capsule = capsule
        c.activePreset = activePreset
        c.onZoomOut = onZoomOut
        c.onZoomIn = onZoomIn
        c.onSelectPreset = onSelectPreset
        c.iconLabels = []
        c.presetButtons = []
        c.presetLabels = []

        func addIconBtn(_ glyph: String, onClick: @escaping () -> Void) {
            let btn = Self.makeBorderlessButton(cornerRadius: 13)
            btn.width = 26
            btn.height = 26
            btn.minWidth = 26
            btn.minHeight = 26
            btn.padding = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 0)
            let tb = WinUI.TextBlock()
            tb.text = glyph
            tb.fontFamily = WinUI.FontFamily("Segoe Fluent Icons")
            tb.fontSize = 11
            tb.horizontalAlignment = .center
            tb.verticalAlignment = .center
            btn.content = tb
            btn.click.addHandler { _, _ in MainActor.assumeIsolated { onClick() } }
            row.children.append(btn)
            c.iconLabels.append(tb)
        }

        addIconBtn("\u{E738}") { c.onZoomOut?() }

        let pctLabel = WinUI.TextBlock()
        pctLabel.text = "\(percent)%"
        pctLabel.fontSize = 12
        pctLabel.width = 38
        pctLabel.textAlignment = .center
        pctLabel.verticalAlignment = .center
        row.children.append(pctLabel)
        c.percentLabel = pctLabel

        addIconBtn("\u{E710}") { c.onZoomIn?() }

        let div = WinUI.Border()
        div.width = 1
        div.height = 14
        div.margin = WinUI.Thickness(left: 4, top: 0, right: 4, bottom: 0)
        div.verticalAlignment = .center
        row.children.append(div)
        c.divider = div

        let presets: [(String, Double)] = [("Compact", 68), ("Fit", 38), ("1:1", 38)]
        for (idx, entry) in presets.enumerated() {
            let btn = Self.makeBorderlessButton(cornerRadius: 13)
            btn.width = entry.1
            btn.height = 26
            btn.minWidth = entry.1
            btn.minHeight = 26
            btn.padding = WinUI.Thickness(left: 0, top: 0, right: 0, bottom: 1)
            let tb = WinUI.TextBlock()
            tb.text = entry.0
            tb.fontSize = 12
            tb.horizontalAlignment = .center
            tb.verticalAlignment = .center
            btn.content = tb
            btn.click.addHandler { [weak c] _, _ in
                MainActor.assumeIsolated { c?.onSelectPreset?(idx) }
            }
            row.children.append(btn)
            c.presetButtons.append(btn)
            c.presetLabels.append(tb)
        }

        capsule.child = row
        c.applyTheme()
        capsule.loaded.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.applyTheme() }
        }
        capsule.actualThemeChanged.addHandler { [weak c] _, _ in
            MainActor.assumeIsolated { c?.applyTheme() }
        }
        return capsule
    }

    func updateWinUIElement(_ capsule: WinUI.Border, context: Context) {
        let c = context.coordinator
        c.activePreset = activePreset
        c.onZoomOut = onZoomOut
        c.onZoomIn = onZoomIn
        c.onSelectPreset = onSelectPreset
        c.percentLabel?.text = "\(percent)%"
        c.applyTheme()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, winUIElement: WinUI.Border, context: Context) -> ViewSize {
        // 5 + 26 + 2 + 38 + 2 + 26 + 2 + 9 + 2 + 68 + 2 + 38 + 2 + 38 + 5 + border(2) = 267
        ViewSize(268.0, 34.0)
    }

    static func dismantleWinUIElement(_ capsule: WinUI.Border, coordinator: Coordinator) {
        coordinator.onZoomOut = nil
        coordinator.onZoomIn = nil
        coordinator.onSelectPreset = nil
        coordinator.percentLabel = nil
        coordinator.divider = nil
        coordinator.iconLabels = []
        coordinator.presetButtons = []
        coordinator.presetLabels = []
    }
}
#else
enum WinUICardStyle {
    case card
    case floating
}

struct WinUICardBackground: View {
    var style: WinUICardStyle = .card
    var cornerRadius: Double = 8

    var body: some View {
        Color.adaptive(
            light: style == .card ? Color(white: 0.96) : Color(white: 0.98),
            dark: style == .card ? Color(white: 0.19) : Color(white: 0.15)
        )
        .cornerRadius(Int(cornerRadius.rounded()))
    }
}

struct WinUIGlyphIcon: View {
    let glyph: String
    var size: Double = 16
    var opacity: Double = 1.0

    var body: some View {
        Text("⏻").font(.system(size: size)).foregroundColor(.gray.opacity(opacity))
    }
}

struct WinUIIconButton: View {
    let glyph: String
    var glyphSize: Double = 13
    var buttonSize: Double = 26
    var enabled: Bool = true
    let action: @MainActor () -> Void

    var body: some View {
        Button(glyph, action: action).disabled(!enabled)
    }
}

struct WinUIConsoleDragHandle: View {
    var height: SwiftCrossUI.Binding<Double>
    var minHeight: Double = 140
    var maxHeight: Double = 640

    var body: some View {
        Divider()
    }
}

struct WinUISegmentedBar: View {
    let labels: [String]
    let selectedIndex: Int
    let onSelect: @MainActor (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(labels.enumerated()), id: \.offset) { idx, title in
                Toggle(title, isOn: Binding(get: { idx == selectedIndex }, set: { if $0 { onSelect(idx) } }))
                    .toggleStyle(.button)
            }
        }
    }
}

struct WinUIFloatingZoomBar: View {
    let percent: Int
    let activePreset: Int?
    let onZoomOut: @MainActor () -> Void
    let onZoomIn: @MainActor () -> Void
    let onSelectPreset: @MainActor (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button("−", action: onZoomOut)
            Text("\(percent)%").font(.caption).foregroundColor(.gray)
            Button("+", action: onZoomIn)
            Button("Compact") { onSelectPreset(0) }
            Button("Fit") { onSelectPreset(1) }
            Button("1:1") { onSelectPreset(2) }
        }
    }
}

struct HoldHardwareButton: View {
    let title: String
    let shortcutHint: String?
    let enabled: Bool
    let onPress: @MainActor (Bool) -> Void

    var body: some View {
        Button(shortcutHint.map { "\(title) (\($0))" } ?? title) {
            onPress(true)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                onPress(false)
            }
        }
        .disabled(!enabled)
    }
}

struct WinUINavItem: View {
    let glyph: String
    let title: String
    let action: @MainActor () -> Void

    var body: some View {
        Button(title, action: action)
    }
}
#endif
