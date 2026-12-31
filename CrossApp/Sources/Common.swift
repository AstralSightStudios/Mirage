import Foundation
import MirageKit
import SwiftCrossUI

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(
            red: Double((v >> 16) & 0xFF) / 255.0,
            green: Double((v >> 8) & 0xFF) / 255.0,
            blue: Double(v & 0xFF) / 255.0
        )
    }

    @MainActor
    func hexString(in environment: EnvironmentValues) -> String {
        let c = resolve(in: environment)
        let r = max(0, min(255, Int((c.red * 255).rounded())))
        let g = max(0, min(255, Int((c.green * 255).rounded())))
        let b = max(0, min(255, Int((c.blue * 255).rounded())))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

/// A titled group of rows on a native WinUI 3 elevated card surface.
struct InspectorSection<Content: View>: View {
    var title: String?
    var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.caption)
                    .emphasized()
                    .foregroundColor(.gray)
                    .padding(.leading, 2)
            }
            VStack(alignment: .leading, spacing: 8) {
                content
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                WinUICardBackground(style: .card, cornerRadius: 8)
            }
        }
        .padding(.top, 10)
    }
}

/// Native WinUI Button (or compact fluent icon button) that copies text to the
/// clipboard with brief visual feedback.
struct CopyButton: View {
    let text: String
    var label: String = "Copy"
    var iconOnly: Bool = false
    @State var copied = false

    var body: some View {
        if iconOnly {
            WinUIIconButton(
                glyph: copied ? "\u{E73E}" : "\u{E8C8}",
                glyphSize: 13,
                buttonSize: 26,
                enabled: !text.isEmpty
            ) {
                copy()
            }
            .help(copied ? "Copied" : label)
        } else {
            Button(copied ? "Copied" : label) {
                copy()
            }
            .disabled(text.isEmpty)
        }
    }

    private func copy() {
        PlatformClipboard.copy(text)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copied = false
        }
    }
}

/// Label on the left, selectable value (and optional compact Copy icon) on the right.
struct InfoRow: View {
    let label: String
    let value: String
    var mono = false
    var copyable = false

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
            Spacer()
            Text(value.isEmpty ? "—" : value)
                .font(mono ? .system(size: 12, design: .monospaced) : .body)
                .foregroundColor(.gray)
                .lineLimit(1)
                .textSelectionEnabled()
            if copyable && !value.isEmpty {
                CopyButton(text: value, iconOnly: true)
            }
        }
    }
}

/// A caption under a control.
struct Footnote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundColor(.gray)
    }
}

/// Segmented control built from native WinUI ToggleButtons.
struct TabBar<Tab: Hashable & RawRepresentable>: View where Tab.RawValue == String {
    let tabs: [Tab]
    @Binding var selection: Tab
    var expanded: Bool = false

    var body: some View {
        if expanded {
            let idx = tabs.firstIndex(of: selection) ?? 0
            WinUISegmentedBar(
                labels: tabs.map(\.rawValue),
                selectedIndex: idx
            ) { newIndex in
                if newIndex >= 0 && newIndex < tabs.count {
                    selection = tabs[newIndex]
                }
            }
        } else {
            HStack(spacing: 4) {
                ForEach(tabs, id: \.self) { tab in
                    Toggle(tab.rawValue, isOn: Binding(
                        get: { selection == tab },
                        set: { active in if active { selection = tab } }
                    ))
                    .toggleStyle(.button)
                }
            }
        }
    }
}

/// A coloured dot for a device's power state.
struct StateDot: View {
    let active: Bool
    var busy = false
    var paused = false

    var body: some View {
        (busy ? Color.orange : paused ? Color.yellow : active ? Color.green : Color.gray.opacity(0.5))
            .frame(width: 8.0, height: 8.0)
            .cornerRadius(4)
    }
}

/// Small aspect-accurate silhouette of a device's screen for lists and headers.
struct DeviceGlyph: View {
    let profile: DeviceProfile?
    var size: Double = 28
    var active = false

    var body: some View {
        let accent = profile.flatMap { Color(hex: $0.accent) } ?? .gray
        let outerRadius = max(5, Int((size * 0.25).rounded()))
        ZStack {
            (active ? accent.opacity(0.22) : Color.gray.opacity(0.14))
                .frame(width: size, height: size)
                .cornerRadius(outerRadius)
            if let screen = profile?.screen {
                let scale = size * 0.62 / Double(max(screen.width, screen.height, 1))
                let w = max(6.0, (Double(screen.width) * scale).rounded())
                let h = max(6.0, (Double(screen.height) * scale).rounded())
                let innerRadius: Int = {
                    if screen.shape == .circle || screen.isRacetrack {
                        return max(2, Int((min(w, h) / 2.0).rounded()))
                    }
                    return max(2, min(Int((min(w, h) / 2.0).rounded()), Int((screen.cornerRadius * scale).rounded())))
                }()
                ZStack {
                    (active ? accent : Color.gray.opacity(0.6))
                        .frame(width: w + 2.0, height: h + 2.0)
                        .cornerRadius(innerRadius + 1)
                    Color.black
                        .frame(width: w, height: h)
                        .cornerRadius(innerRadius)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

extension AppModel {
    func shellText(_ s: DeviceSession.ShellStatus, device: VirtualDevice) -> String {
        switch s {
        case .disabled: return device.options.shell ? "Starts at boot" : "Off"
        case .injecting: return "Starting…"
        case .ready(let pid): return "NSH (task \(pid))"
        case .failed(let m): return "Failed: \(m)"
        case .unavailable: return "Unavailable"
        }
    }

    func batterySummary(for device: VirtualDevice) -> String {
        let session = sessions[device.id]
        let b = session?.battery ?? device.options.battery ?? BatteryState()
        return "\(b.level)%\(b.charging ? ", charging" : "")"
    }
}
