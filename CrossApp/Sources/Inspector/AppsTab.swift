import Foundation
import MirageKit
import SwiftCrossUI

/// Watchfaces and quick apps on the device, through the companion core over
/// the emulator's Bluetooth bridge.
struct AppsTab: View {
    var model: AppModel
    let device: VirtualDevice
    @State var showLog = false
    @Environment(\.chooseFile) var chooseFile

    var body: some View {
        let ab = model.astrobox
        let session = model.session(device.id)
        let abState = ab.state
        let abDeviceID = ab.deviceID
        let abConnectingHere = abState == .connecting && abDeviceID == device.id
        let connected = abDeviceID == device.id && abState == .connected
        let _ = ab.log.count
        let _ = ab.lastError
        VStack(alignment: .leading, spacing: 0) {
            if model.isManagedByAstroBox(device.id) || model.astroboxSendingDeviceID == device.id {
                InspectorSection("AstroBox Handoff") {
                    Text("当前设备已交由 AstroBox 管理").emphasized()
                    Footnote("恢复内置应用管理前，请先在 AstroBox 断开桥接。")
                    Button("恢复内置管理") { model.resumeBuiltInCompanion(device.id) }
                        .winUIAccentButton()
                        .disabled(model.astroboxSendingDeviceID != nil)
                }
            } else if !ab.isAvailable {
                #if os(Windows)
                unavailable("Companion core not built",
                            "Build it with Scripts\\build-companion-core.ps1, then rebuild Mirage, to manage watchfaces and quick apps.")
                #else
                unavailable("Companion core not built",
                            "This build of Mirage doesn’t include the companion core, so watchfaces and quick apps can’t be managed.")
                #endif
            } else if !device.binding.bound {
                unavailable("Device not bound",
                            "The companion core connects to bound devices. Turn on “Bound to a phone” in Binding.")
            } else if !device.options.bluetoothBridge {
                unavailable("Bluetooth bridge off", "Enable the Bluetooth bridge in Device Settings.")
            } else if !session.state.isActive {
                unavailable("Device not running", "Boot the device, then connect the companion core to it.")
            } else {
                InspectorSection("Companion") {
                    HStack(spacing: 8) {
                        StateDot(active: connected, busy: abConnectingHere)
                        VStack(alignment: .leading, spacing: 1) {
                            if connected, let info = ab.info {
                                Text(info.name.isEmpty ? "Connected" : info.name).emphasized()
                                Footnote("\(info.model) · \(info.firmwareVersion)")
                            } else if abConnectingHere {
                                Text("Connecting…").emphasized()
                                Footnote("Confirm the pairing request on the device if prompted.")
                            } else {
                                Text("Not connected").emphasized()
                                Footnote(abDeviceID != nil && abDeviceID != device.id && abState == .connected
                                         ? "Connected to another device"
                                         : "Bluetooth bridge 127.0.0.1:\(session.bluetoothPort.map(String.init) ?? "—")")
                            }
                        }
                        Spacer()
                        if connected {
                            Button("Disconnect") { Task { await ab.disconnect() } }
                        } else if abConnectingHere {
                            Button("Cancel") { Task { await ab.disconnect() } }
                        } else {
                            Button("Connect") {
                                guard let port = session.bluetoothPort else { return }
                                Task {
                                    await ab.connect(device: device, port: port,
                                                     stateDirectory: model.library.paths(for: device).astrobox)
                                }
                            }
                            .winUIAccentButton()
                            .disabled(session.bluetoothPort == nil || session.state != .running)
                        }
                    }
                    if connected, let info = ab.info {
                        Divider()
                        InfoRow(label: "Serial Number", value: info.serialNumber, mono: true)
                        InfoRow(label: "Firmware", value: info.firmwareVersion)
                        if let b = info.battery { InfoRow(label: "Battery", value: "\(b)%") }
                    }
                }
                if connected {
                    InspectorSection("Install") {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Install App or Watchface")
                                Footnote(".canopus, .rpk quick apps, or .bin/.mwz watchfaces")
                            }
                            Spacer()
                            Button("Choose…") { choose() }
                                .winUIAccentButton()
                        }
                        ForEach(ab.installs) { i in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(i.file).font(.caption).lineLimit(1)
                                    Spacer()
                                    Text("\(Int(i.progress * 100))%").font(.caption).foregroundColor(.gray)
                                }
                                ProgressView(value: i.progress)
                                Footnote(i.message)
                            }
                        }
                    }
                    InspectorSection("Watchfaces (\(ab.watchfaces.count))") {
                        if ab.watchfaces.isEmpty {
                            Footnote(ab.loadingApps ? "Loading…" : "None")
                        }
                        ForEach(ab.watchfaces) { w in
                            HStack(spacing: 6) {
                                StateDot(active: w.current)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(w.name).lineLimit(1)
                                    Footnote(w.id)
                                }
                                Spacer()
                                Menu("…") {
                                    Button("Use") { Task { await ab.setWatchface(w.id) } }.disabled(w.current)
                                    Button("Remove") { Task { await ab.removeWatchface(w.id) } }.disabled(!w.canRemove)
                                }
                            }
                        }
                    }
                    InspectorSection("Quick Apps (\(ab.quickApps.count))") {
                        if ab.quickApps.isEmpty {
                            Footnote(ab.loadingApps ? "Loading…" : "None")
                        }
                        ForEach(ab.quickApps) { app in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(app.name.isEmpty ? app.packageName : app.name).lineLimit(1)
                                    Footnote([app.packageName, app.version].filter { !$0.isEmpty }.joined(separator: " · "))
                                }
                                Spacer()
                                Menu("…") {
                                    Button("Open") { Task { await ab.launch(app) } }
                                    Button("Remove") { Task { await ab.remove(app) } }
                                }
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button(ab.loadingApps ? "Refreshing…" : "Refresh") {
                            Task { await ab.refreshApps() }
                        }
                        .disabled(ab.loadingApps)
                    }
                    .padding(.top, 8)
                }
                if let err = ab.lastError, ab.deviceID == device.id {
                    Text(err).font(.caption).foregroundColor(.orange).padding(.top, 10).textSelectionEnabled()
                }
                HStack {
                    Toggle("Companion log", isOn: $showLog)
                    Spacer()
                    if showLog && !ab.log.isEmpty {
                        CopyButton(text: ab.log.suffix(300).joined(separator: "\n"), label: "Copy Log")
                    }
                }
                .padding(.top, 14)
                if showLog {
                    ScrollView {
                        Text(ab.log.isEmpty ? "No companion log entries yet." : ab.log.suffix(300).joined(separator: "\n"))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(Color(white: 0.85))
                            .textSelectionEnabled()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color(white: 0.08))
                    .cornerRadius(6)
                    .frame(height: 180.0)
                    .padding(.top, 6)
                }
            }
        }
    }

    private func choose() {
        Task {
            guard let url = await chooseFile(title: "Install on \(device.name)", defaultButtonLabel: "Install") else { return }
            guard let kind = AstroBoxService.Kind.of(url) else {
                model.report("Unsupported file", "\(url.lastPathComponent): install .rpk quick apps, Canopus packages (.canopus), or watchface packages (.bin, .mwz).")
                return
            }
            await model.astrobox.install(url, kind: kind)
        }
    }

    private func unavailable(_ title: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundColor(.gray).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}
