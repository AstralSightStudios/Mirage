import Foundation
import MirageKit
import Observation
import SwiftCrossUI

/// Shared UI toggles for the main window so app menus and toolbars stay in sync.
@MainActor
@Observable
final class HubUIState {
    var showInspector = true
    var showConsole = false
    var showDeviceSettings = false
    var showBattery = false
    var confirmErase = false
    var confirmQuit = false
    var deleteTarget: VirtualDevice?
    var shuttingDownForQuit = false
    var allowWindowClose = false
    var consoleHeight: Double = 290
    var tab: InspectorTab = .info
    var zoom: StageZoomMode = .compact
    @ObservationIgnored var openWindowHandler: ((String) -> Void)?
    @ObservationIgnored var importFirmwareHandler: ((Bool) -> Void)?
}

enum ShutdownOnQuitPreference {
    static let key = "shutdownOnQuit"

    static var isEnabled: Bool {
        get {
            if MirageLibrary.defaults.object(forKey: key) == nil { return true }
            return MirageLibrary.defaults.bool(forKey: key)
        }
        set {
            MirageLibrary.setPreference(newValue, forKey: key)
        }
    }
}

/// The main window: native WinUI SplitView sidebar on the left, selected
/// device stage + console in the middle, inspector on the right.
struct HubView: View {
    var model: AppModel
    var ui: HubUIState
    @Environment(\.openWindow) var openWindow
    @Environment(\.chooseFile) var chooseFile

    var body: some View {
        // Eagerly read @Observable properties used inside lazy Binding(get:) closures
        // so SwiftCrossUI registers Observation tracking for sheet/alert presentation & dismissal.
        let showNewDevice = model.showNewDevice
        let showDeviceSettings = ui.showDeviceSettings
        let showBattery = ui.showBattery
        let confirmErase = ui.confirmErase
        let confirmQuit = ui.confirmQuit
        let pendingDelete = ui.deleteTarget
        let activeAlert = model.alert
        let zoomMode = ui.zoom
        let consoleHeight = ui.consoleHeight
        let activeTab = ui.tab

        NavigationSplitView {
            DeviceSidebar(model: model, ui: ui)
                .frame(minWidth: 268)
        } detail: {
            if let device = model.device(model.selection) {
                VStack(spacing: 0) {
                    DeviceToolbar(model: model, ui: ui, device: device)
                    Divider()
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            StageView(
                                model: model,
                                device: device,
                                zoom: Binding(get: { zoomMode }, set: { ui.zoom = $0 })
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            if ui.showConsole {
                                WinUIConsoleDragHandle(
                                    height: Binding(get: { consoleHeight }, set: { ui.consoleHeight = $0 })
                                )
                                ConsolePane(
                                    model: model,
                                    device: device,
                                    paneHeight: Binding(get: { consoleHeight }, set: { ui.consoleHeight = $0 })
                                )
                                .frame(height: consoleHeight)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if ui.showInspector {
                            Divider()
                            InspectorView(
                                model: model,
                                device: device,
                                tab: Binding(get: { activeTab }, set: { ui.tab = $0 })
                            )
                            .frame(width: 356.0)
                            .frame(maxHeight: .infinity)
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Text("No Devices")
                } description: {
                    Text("Create a device from an official firmware package or browse MiWear Firmware Archives.")
                } actions: {
                    HStack(spacing: 8) {
                        Button("New Device…") { model.newDevice() }
                            .winUIAccentButton()
                        Button("Browse Firmware Archives…") { openWindow(id: "archives") }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { showNewDevice }, set: { model.showNewDevice = $0 })) {
            NewDeviceView(model: model, initialFirmware: model.newDeviceFirmware)
        }
        .sheet(isPresented: Binding(get: { showDeviceSettings }, set: { ui.showDeviceSettings = $0 })) {
            if let device = model.device(model.selection) {
                DeviceSettingsView(model: model, device: device)
            }
        }
        .sheet(isPresented: Binding(get: { showBattery }, set: { ui.showBattery = $0 })) {
            if let device = model.device(model.selection) {
                BatteryControlView(model: model, device: device)
            }
        }
        .alert(
            Binding(
                get: {
                    guard confirmErase, let d = model.device(model.selection) else { return nil }
                    return "Erase “\(d.name)”?\n\nAll data on the device is lost. Its identity and binding keys are preserved."
                },
                set: { if $0 == nil { ui.confirmErase = false } }
            )
        ) {
            Button("Erase") {
                if let id = model.selection { model.eraseDevice(id) }
                ui.confirmErase = false
            }
            Button("Cancel") { ui.confirmErase = false }
        }
        .alert(
            Binding(
                get: {
                    guard confirmQuit else { return nil }
                    let n = model.runningCount
                    let header = n == 1 ? "A device is running" : "\(n) devices are running"
                    return "\(header)\n\nShut them down before quitting? Devices left running keep going in the background, and Mirage reattaches to them next time."
                },
                set: { if $0 == nil { ui.confirmQuit = false } }
            )
        ) {
            Button("Shut Down and Quit") {
                ui.confirmQuit = false
                ui.shuttingDownForQuit = true
                Task { @MainActor in
                    defer { ui.shuttingDownForQuit = false }
                    do {
                        try await model.shutdownAll()
                        ui.allowWindowClose = true
                        exit(0)
                    } catch {
                        model.report(error, "Couldn’t shut down every device")
                    }
                }
            }
            Button("Keep Running") {
                ui.confirmQuit = false
                ui.allowWindowClose = true
                exit(0)
            }
            Button("Cancel") { ui.confirmQuit = false }
        }
        .alert(
            Binding(
                get: {
                    pendingDelete.map { "Delete “\($0.name)”?\n\nIts storage images, logs and pairing data are permanently deleted." }
                },
                set: { if $0 == nil { ui.deleteTarget = nil } }
            )
        ) {
            Button("Delete Device") {
                if let target = pendingDelete { model.deleteDevice(target.id) }
                ui.deleteTarget = nil
            }
            Button("Cancel") { ui.deleteTarget = nil }
        }
        .alert(Binding(get: { activeAlert.map { $0.message.isEmpty ? $0.title : "\($0.title)\n\n\($0.message)" } },
                       set: { if $0 == nil { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        }
        .onAppear {
            ui.openWindowHandler = { id in openWindow(id: id) }
            ui.importFirmwareHandler = { directory in
                Task {
                    guard let url = await chooseFile(
                        title: directory ? "Import Unpacked Firmware Folder" : "Import Firmware Package",
                        defaultButtonLabel: "Import",
                        allowSelectingFiles: !directory,
                        allowSelectingDirectories: directory
                    ) else { return }
                    model.importFirmware(at: url)
                }
            }
        }
        .mirageWindowClosing {
            guard !ui.allowWindowClose,
                  !ui.shuttingDownForQuit,
                  ShutdownOnQuitPreference.isEnabled,
                  model.runningCount > 0 else {
                return false
            }
            ui.confirmQuit = true
            return true
        }
    }
}

// MARK: - Sidebar

enum SidebarFamilyFilter: String, CaseIterable {
    case all = "All"
    case band = "Bands"
    case watch = "Watches"
}

struct DeviceSidebar: View {
    var model: AppModel
    var ui: HubUIState
    @State var search = ""
    @State var family: SidebarFamilyFilter = .all
    @Environment(\.openWindow) var openWindow
    @Environment(\.revealFile) var revealFile

    var body: some View {
        let filtered = model.devices.filter { d in
            let matchesSearch = search.isEmpty
                || d.name.localizedCaseInsensitiveContains(search)
                || (model.firmware(d.firmwareID)?.version.localizedCaseInsensitiveContains(search) ?? false)
                || (model.profile(d.profileID)?.name.localizedCaseInsensitiveContains(search) ?? false)
            let matchesFamily: Bool = {
                switch family {
                case .all: return true
                case .band: return model.profile(d.profileID)?.family == .band
                case .watch: return model.profile(d.profileID)?.family == .watch
                }
            }()
            return matchesSearch && matchesFamily
        }
        let ordered = filtered.filter { model.state(of: $0.id).isActive }
            + filtered.filter { !model.state(of: $0.id).isActive }

        let selectedID = model.selection
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search devices", text: $search)

            HStack(spacing: 6) {
                Text("Devices")
                    .font(.subheadline)
                    .emphasized()
                    .foregroundColor(.gray)
                Spacer()
                Picker(of: SidebarFamilyFilter.allCases.map(\.rawValue), selection: Binding(
                    get: { family.rawValue },
                    set: { title in
                        if let title, let match = SidebarFamilyFilter(rawValue: title) {
                            family = match
                        }
                    }
                ))
                Button("+ New") { model.newDevice() }
                    .winUIAccentButton()
            }

            ScrollView {
                List(ordered, selection: Binding(get: { selectedID }, set: { model.selection = $0 })) { device in
                    DeviceRow(model: model, device: device)
                        .mirageContextMenu(
                            onOpen: { model.selection = device.id },
                            items: {
                                let active = model.state(of: device.id).isActive
                                return [
                                    .action(active ? "Shut Down" : "Boot") {
                                        active ? model.shutdown(device.id) : model.boot(device.id)
                                    },
                                    .action("Restart", enabled: active) {
                                        model.restart(device.id)
                                    },
                                    .separator,
                                    .action("Duplicate", enabled: !active) {
                                        model.duplicateDevice(device.id)
                                    },
                                    .action("Show Files") {
                                        revealFile?(model.library.deviceDirectory(device.id))
                                    },
                                    .separator,
                                    .action("Delete…", enabled: !active) {
                                        ui.deleteTarget = device
                                    },
                                ]
                            }
                        )
                }
                .mirageDoubleClick {
                    if let id = model.selection, !model.state(of: id).isActive {
                        model.boot(id)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                WinUINavItem(glyph: "\u{E7B8}", title: "Firmware Archives") {
                    openWindow(id: "archives")
                }
                WinUINavItem(glyph: "\u{E7F4}", title: "Device Profiles") {
                    openWindow(id: "profiles")
                }
                WinUINavItem(glyph: "\u{E713}", title: "Settings") {
                    openWindow(id: "settings")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }
}

struct DeviceRow: View {
    var model: AppModel
    let device: VirtualDevice

    var body: some View {
        let profile = model.profile(device.profileID)
        let state = model.state(of: device.id)
        let job = model.deviceJobs[device.id]
        HStack(spacing: 9) {
            DeviceGlyph(profile: profile, size: 30, active: state.isActive)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(device.name).emphasized().lineLimit(1)
                    if state.isActive || job != nil {
                        StateDot(active: state.isActive, busy: job != nil, paused: state == .paused)
                    }
                }
                Text(job?.title ?? (state.isActive ? state.title : profile?.name ?? device.profileID))
                    .font(.caption)
                    .foregroundColor(.gray)
                    .lineLimit(1)
            }
            Spacer()
            if let job {
                ProgressView(value: job.progress).frame(width: 56.0)
            } else if let fw = model.firmware(device.firmwareID) {
                Text(fw.version).font(.caption).foregroundColor(.gray)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Device Toolbar

struct DeviceToolbar: View {
    @Environment(\.openWindow) var openWindow
    @Environment(\.revealFile) var revealFile
    var model: AppModel
    var ui: HubUIState
    let device: VirtualDevice

    var body: some View {
        let session = model.session(device.id)
        let active = session.state.isActive
        let battery = session.battery ?? device.options.battery ?? BatteryState()
        let showConsole = ui.showConsole
        let showInspector = ui.showInspector

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).font(.headline).lineLimit(1)
                Text(model.firmware(device.firmwareID).map { "HyperOS \($0.version)" } ?? "Missing firmware")
                    .font(.caption)
                    .foregroundColor(.gray)
            }

            Spacer()

            Button("\(battery.level)%\(battery.charging ? " ⚡" : "")") {
                ui.showBattery = true
            }
            .help("Battery: \(battery.level)%\(battery.charging ? ", charging" : "")")

            Button("Screenshot") { screenshot(session) }
                .disabled(!active)
                .help("Save screenshot to Desktop")

            Divider().frame(height: 18.0)

            if active {
                Button("Shut Down") { model.shutdown(device.id) }
                    .disabled(session.state == .stopping)
            } else {
                Button("Boot") { model.boot(device.id) }
                    .winUIAccentButton()
                    .disabled(model.deviceJobs[device.id] != nil)
            }

            Menu("More") {
                Button("Restart") { model.restart(device.id) }.disabled(!active)
                if session.state == .paused {
                    Button("Resume") { Task { await session.resume() } }
                } else {
                    Button("Pause") { Task { await session.pause() } }
                        .disabled(session.state != .running)
                }
                Button("Force Quit") { model.forceQuit(device.id) }.disabled(!active)
                Divider()
                Button("Copy QEMU Command Line") {
                    if let cmd = session.commandLine { PlatformClipboard.copy(cmd) }
                }
                .disabled(session.commandLine == nil)
                Button("Show Logs") { revealFile?(model.library.paths(for: device).logs) }
                Divider()
                Button("Erase All Content and Settings…") { ui.confirmErase = true }.disabled(active)
            }

            Divider().frame(height: 18.0)

            Button("Settings") { ui.showDeviceSettings = true }
            Toggle("Console", isOn: Binding(get: { showConsole }, set: { ui.showConsole = $0 }))
                .toggleStyle(.button)
            Button("Files") { openWindow(id: "files") }
            Toggle("Inspector", isOn: Binding(get: { showInspector }, set: { ui.showInspector = $0 }))
                .toggleStyle(.button)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func screenshot(_ session: DeviceSession) {
        guard let png = session.screenshotPNG() else { return }
        let dir = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: ".")
        let url = dir.appendingPathComponent("\(device.name) \(stamp).png")
        do {
            try png.write(to: url)
            model.report("Screenshot saved", url.path)
        } catch {
            model.report(error, "Couldn’t save the screenshot")
        }
    }
}
