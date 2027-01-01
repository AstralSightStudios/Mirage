import Foundation
import MirageKit
import SwiftCrossUI

enum StageZoomMode: Equatable {
    case compact
    case fit
    /// Points per panel pixel.
    case scale(Double)

    func resolve(fit: Double) -> Double {
        switch self {
        case .compact:
            return max(0.28, min(0.60, fit * 0.72))
        case .fit:
            return fit
        case .scale(let s):
            return s
        }
    }
}

/// The selected device's stage: adaptive-scaled screen, native WinUI
/// press-and-hold hardware buttons beside the screen, live uptime/status,
/// AstroBox handoff, error reporting, and native WinUI zoom controls.
struct StageView: View {
    var model: AppModel
    let device: VirtualDevice
    @Binding var zoom: StageZoomMode
    @State var now = Date()

    var body: some View {
        if let profile = model.profile(device.profileID) {
            let session = model.session(device.id)
            let geo = ChromeGeometry(profile: profile)
            GeometryReader { proxy in
                let stageW = proxy.size.width.isFinite ? proxy.size.width : 640.0
                let stageH = proxy.size.height.isFinite ? proxy.size.height : 560.0
                let availW = max(240.0, stageW - 48.0)
                let availH = max(240.0, stageH - 170.0)
                let totalW = Double(geo.card.width) + (profile.buttons.isEmpty ? 0.0 : 244.0)
                let totalH = Double(geo.card.height)
                let fit = max(0.22, min(availW / max(totalW, 1), availH / max(totalH, 1), 2.5))
                let scale = max(0.22, min(3.0, zoom.resolve(fit: fit)))
                let screenW = max(64, Int((Double(profile.screen.width) * scale).rounded()))
                let screenH = max(64, Int((Double(profile.screen.height) * scale).rounded()))
                let screenRadius: Double = {
                    if profile.screen.shape == .circle || profile.screen.isRacetrack {
                        return Double(min(screenW, screenH)) / 2.0
                    }
                    return min(Double(min(screenW, screenH)) / 2.0, profile.screen.cornerRadius * scale)
                }()
                let bezelPad = max(8, Int((Double(geo.cardPadding) * scale).rounded()))
                let outerRadius = Int(screenRadius.rounded()) + bezelPad
                let contentW = Double(screenW + bezelPad * 2) + (profile.buttons.isEmpty ? 0.0 : 244.0) + 48.0
                let contentH = Double(screenH + bezelPad * 2) + 170.0 + 48.0
                let needsScroll = contentW > stageW || contentH > stageH

                let stageBody = VStack(spacing: 16) {
                    HStack(alignment: .center, spacing: 18) {
                        // Symmetric spacer mirrors the hardware button column on the
                        // right so the watch screen stays centered with the caption
                        // (matching macOS `ScreenCenteredLayout`).
                        if !profile.buttons.isEmpty {
                            Color.clear.frame(width: 104.0, height: 1.0)
                        }

                        // Device screen inside bezel
                        ZStack {
                            Color(white: 0.12)
                                .frame(width: Double(screenW + bezelPad * 2), height: Double(screenH + bezelPad * 2))
                                .cornerRadius(outerRadius)
                            ZStack {
                                Color.black
                                screenContent(
                                    profile: profile,
                                    session: session,
                                    width: screenW,
                                    height: screenH,
                                    cornerRadius: screenRadius
                                )
                            }
                            .frame(width: Double(screenW), height: Double(screenH))
                            .cornerRadius(Int(screenRadius.rounded()))
                        }

                        // Native WinUI press-and-hold hardware buttons
                        if !profile.buttons.isEmpty {
                            VStack(spacing: 8) {
                                Footnote("BUTTONS")
                                ForEach(profile.buttons) { button in
                                    HoldHardwareButton(
                                        title: button.title,
                                        shortcutHint: Self.shortcutHint(for: button.qcode),
                                        enabled: session.state == .running
                                    ) { down in
                                        Task { await session.button(button.qcode, down: down) }
                                    }
                                    .help("\(button.title) · Hold to keep pressed\(Self.shortcutHint(for: button.qcode).map { " · Key: \($0)" } ?? "")")
                                }
                            }
                            .frame(width: 104.0)
                        }
                    }

                    StageCaption(
                        model: model,
                        device: device,
                        profile: profile,
                        session: session,
                        now: now
                    )
                }
                .padding(24)

                ZStack(alignment: .bottomTrailing) {
                    if needsScroll {
                        ScrollView([.horizontal, .vertical]) {
                            stageBody
                                .frame(minWidth: max(240.0, stageW), minHeight: max(220.0, stageH), alignment: .center)
                        }
                        .mirageDisableFocusScroll()
                        .frame(width: max(240.0, stageW), height: max(220.0, stageH))
                    } else {
                        stageBody
                            .frame(width: max(240.0, stageW), height: max(220.0, stageH), alignment: .center)
                    }

                    StageZoomBar(scale: scale, zoom: $zoom)
                        .padding(16)
                }
            }
            .task(id: "\(device.id)\(session.state.isActive)") {
                while !Task.isCancelled && session.state.isActive {
                    now = Date()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        } else {
            ContentUnavailableView {
                Text("Unknown Device Profile")
            } description: {
                Text("“\(device.profileID)” is not in Device Profiles.")
            }
        }
    }

    @ViewBuilder
    private func screenContent(
        profile: DeviceProfile,
        session: DeviceSession,
        width: Int,
        height: Int,
        cornerRadius: Double
    ) -> some View {
        if session.state.isActive {
            ZStack {
                DeviceScreen(
                    session: session,
                    profile: profile,
                    width: width,
                    height: height,
                    cornerRadius: cornerRadius
                )
                if session.screenSize == nil || session.state == .launching {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(session.state == .launching ? "Starting…" : "Connecting…").foregroundColor(.white)
                    }
                } else if session.state == .paused {
                    Text("Paused").font(.headline).foregroundColor(.white)
                } else if session.state == .stopping {
                    Text("Shutting down…").foregroundColor(.white)
                }
            }
        } else if let job = model.deviceJobs[device.id] {
            VStack(spacing: 8) {
                Text(job.title).foregroundColor(.white)
                ProgressView(value: job.progress).frame(width: Double(max(80, width - 48)))
                Text(job.detail).font(.caption).foregroundColor(.gray).lineLimit(1)
            }
            .padding(12)
        } else {
            WinUIGlyphIcon(glyph: "\u{E7E8}", size: 32, opacity: 0.22)
        }
    }

    private static func shortcutHint(for qcode: String) -> String? {
        switch qcode {
        case "home": return "Home"
        case "pgdn": return "PgDn"
        case "pgup": return "PgUp"
        default: return nil
        }
    }
}

private struct StageCaption: View {
    var model: AppModel
    let device: VirtualDevice
    let profile: DeviceProfile
    let session: DeviceSession
    let now: Date

    var body: some View {
        let fw = model.firmware(device.firmwareID)
        VStack(spacing: 8) {
            Text(device.name).font(.title3).emphasized()
            Footnote("\(profile.name) · HyperOS \(fw?.version ?? "?")")

            VStack(spacing: 8) {
                Group {
                    if session.state == .stopped {
                        if model.deviceJobs[device.id] == nil {
                            Button("Boot") { model.boot(device.id) }
                                .winUIAccentButton()
                                .frame(minWidth: 96)
                        }
                    } else {
                        HStack(spacing: 6) {
                            StateDot(active: session.state == .running, busy: session.state == .launching || session.state == .stopping, paused: session.state == .paused)
                            Text(statusText).font(.callout).foregroundColor(.gray)
                        }
                    }
                }
                .frame(height: 34.0)

                let sending = model.astroboxSendingDeviceID == device.id
                let managed = model.isManagedByAstroBox(device.id)
                Button(sending ? "正在发送…" : (managed ? "重新发送到 AstroBox" : "使用 AstroBox 连接")) {
                    model.connectUsingAstroBox(device.id)
                }
                .disabled(!model.canSendToAstroBox(device.id))
            }
            .padding(.top, 4)

            if let err = session.lastError, session.state == .stopped {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
                    .textSelectionEnabled()
                    .frame(maxWidth: 460)
            }
        }
    }

    private var statusText: String {
        var parts = [session.state.title]
        if let started = session.startedAt, session.state == .running || session.state == .paused {
            let elapsed = max(0, Int(now.timeIntervalSince(started)))
            parts.append(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
        }
        switch session.shell {
        case .injecting: parts.append("starting shell")
        case .failed: parts.append("no shell")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

private struct StageZoomBar: View {
    let scale: Double
    @Binding var zoom: StageZoomMode

    private var activePreset: Int? {
        switch zoom {
        case .compact: return 0
        case .fit: return 1
        case .scale(let s) where abs(s - 1.0) < 0.01: return 2
        default: return nil
        }
    }

    var body: some View {
        WinUIFloatingZoomBar(
            percent: Int((scale * 100).rounded()),
            activePreset: activePreset,
            onZoomOut: { zoom = .scale(max(0.22, scale / 1.2)) },
            onZoomIn: { zoom = .scale(min(3.0, scale * 1.2)) },
            onSelectPreset: { idx in
                switch idx {
                case 0: zoom = .compact
                case 1: zoom = .fit
                case 2: zoom = .scale(1.0)
                default: break
                }
            }
        )
    }
}
