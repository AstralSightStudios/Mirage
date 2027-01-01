import Foundation
import MirageKit
import SwiftCrossUI

enum InspectorTab: String, CaseIterable {
    case info = "Info", apps = "Apps", storage = "Storage", binding = "Binding"
}

struct InspectorView: View {
    var model: AppModel
    let device: VirtualDevice
    @Binding var tab: InspectorTab

    var body: some View {
        VStack(spacing: 0) {
            TabBar(tabs: InspectorTab.allCases, selection: $tab, expanded: true)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch tab {
                    case .info: InfoTab(model: model, device: device)
                    case .apps: AppsTab(model: model, device: device)
                    case .storage: StorageTab(model: model, device: device)
                    case .binding: BindingTab(model: model, device: device)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
    }
}

// MARK: - Info

struct InfoTab: View {
    var model: AppModel
    let device: VirtualDevice
    @State var name = ""
    @State var nameFor: UUID?
    @State var confirmDelete = false
    @State var switchTo: Firmware?
    @Environment(\.revealFile) var revealFile

    var body: some View {
        let profile = model.profile(device.profileID)
        let fw = model.firmware(device.firmwareID)
        let session = model.session(device.id)
        let pendingSwitch = switchTo
        VStack(alignment: .leading, spacing: 0) {
            InspectorSection {
                HStack(spacing: 8) {
                    Text("Name")
                    TextField("Name", text: $name)
                        .onSubmit(perform: rename)
                    if !name.trimmingCharacters(in: .whitespaces).isEmpty && name != device.name {
                        WinUIIconButton(glyph: "\u{E73E}", glyphSize: 13, buttonSize: 26) {
                            rename()
                        }
                        .help("Save Name (Enter)")
                    }
                }
                InfoRow(label: "Model", value: profile?.name ?? device.profileID)
                InfoRow(label: "OS", value: fw.map { "HyperOS \($0.version)" } ?? "Missing firmware")
            }
            InspectorSection("Hardware & Identity") {
                InfoRow(label: "Product", value: fw?.product ?? "", mono: true)
                InfoRow(label: "Chip", value: profile?.chip.uppercased() ?? "")
                InfoRow(label: "Display", value: profile.map { "\($0.screen.width) × \($0.screen.height)\($0.screen.shape == .circle ? " round" : "")" } ?? "")
                InfoRow(label: "Storage", value: profile?.storage.kindTitle ?? "")
                InfoRow(label: "Device ID", value: device.identity.did, mono: true, copyable: true)
                InfoRow(label: "Serial Number", value: device.identity.serial, mono: true, copyable: true)
                InfoRow(label: "Bluetooth", value: device.identity.bluetoothAddress, mono: true, copyable: true)
                InfoRow(label: "Identifier", value: device.id.uuidString, mono: true, copyable: true)
            }
            InspectorSection("Runtime") {
                InfoRow(label: "State", value: session.state.title)
                if let pid = session.pid { InfoRow(label: "QEMU Process", value: "\(pid)", mono: true) }
                if let port = session.bluetoothPort {
                    InfoRow(label: "Bluetooth Bridge", value: "127.0.0.1:\(port)", mono: true, copyable: true)
                }
                InfoRow(label: "Shell", value: model.shellText(session.shell, device: device))
                InfoRow(label: "Battery", value: model.batterySummary(for: device))
                InfoRow(label: "Last Booted", value: device.lastBootedAt.map(Format.relative) ?? "Never")
                InfoRow(label: "Created", value: Format.date(device.createdAt))
                if let cmd = session.commandLine {
                    Divider()
                    HStack {
                        Footnote("QEMU Command Line")
                        Spacer()
                        CopyButton(text: cmd, label: "Copy QEMU Command Line", iconOnly: true)
                    }
                    Text(cmd)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.gray)
                        .lineLimit(5)
                        .textSelectionEnabled()
                }
            }
            if let fw, let profile {
                let others = model.firmwares.filter { profile.runs($0) && $0.id != fw.id }
                InspectorSection("Firmware") {
                    InfoRow(label: "Installed", value: fw.id, mono: true)
                    if others.isEmpty {
                        Footnote("No other firmware for \(profile.name) in the library.")
                    } else {
                        Menu("Install Other Version") {
                            ForEach(others) { other in
                                Button("\(other.marketingName) \(other.version)") { switchTo = other }
                            }
                        }
                        .disabled(session.state.isActive || model.deviceJobs[device.id] != nil)
                    }
                }
            }
            HStack(spacing: 6) {
                Button("Show Files") { revealFile?(model.library.deviceDirectory(device.id)) }
                Spacer()
                Button("Duplicate") { model.duplicateDevice(device.id) }
                    .disabled(session.state.isActive)
                Button("Delete…") { confirmDelete = true }
                    .disabled(session.state.isActive)
            }
            .padding(.top, 14)
        }
        .onAppear { sync() }
        .onChange(of: device.id) { sync() }
        .alert("Delete “\(device.name)”?\n\nIts storage images, logs and pairing data are permanently deleted.", isPresented: $confirmDelete) {
            Button("Delete Device") { model.deleteDevice(device.id) }
            Button("Cancel") {}
        }
        .alert(Binding(get: { pendingSwitch.map { "Install \($0.version)?\n\nThe firmware partitions are rewritten; user data survives when the new images fit." } },
                       set: { if $0 == nil { switchTo = nil } })) {
            Button("Install") { if let fw = pendingSwitch { model.switchFirmware(device.id, to: fw) }; switchTo = nil }
            Button("Cancel") { switchTo = nil }
        }
    }

    private func sync() {
        name = device.name
        nameFor = device.id
    }

    private func rename() {
        var d = device
        d.name = name.trimmingCharacters(in: .whitespaces)
        if !d.name.isEmpty, d.name != device.name { model.update(d) }
    }
}

// MARK: - Storage

struct StorageTab: View {
    var model: AppModel
    let device: VirtualDevice
    @State var confirmErase = false
    @Environment(\.revealFile) var revealFile
    @Environment(\.openWindow) var openWindow

    var body: some View {
        let inspection = model.storageInspectionState(for: device.id)
        let snapshot: DeviceStorage.StorageInspectionSnapshot? = {
            if case .loaded(let snapshot) = inspection { return snapshot }
            return nil
        }()
        let images = snapshot?.images ?? []
        let active = model.state(of: device.id).isActive
        VStack(alignment: .leading, spacing: 0) {
            if let job = model.deviceJobs[device.id] {
                InspectorSection("Job In Progress") {
                    Text(job.title).emphasized()
                    ProgressView(value: job.progress)
                    Footnote(job.detail)
                }
            }
            InspectorSection("Files") {
                HStack(spacing: 8) {
                    Button("Browse Files…") { openWindow(id: "files") }
                        .winUIAccentButton()
                    Footnote(active ? "Live tree through NSH shell"
                             : "Offline /data and romfs images")
                }
            }
            if case .loading = inspection {
                InspectorSection { ProgressView("Inspecting storage…") }
            } else if case .unavailable(let message) = inspection {
                InspectorSection("Storage unavailable") { Footnote(message) }
            }
            InspectorSection("Images") {
                ForEach(images) { img in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(img.role.title)
                            Spacer()
                            if img.exists {
                                Text(Format.bytes(img.size)).foregroundColor(.gray)
                                Button("Show") {
                                    model.revealStorageImage(device.id, role: img.role) { revealFile?($0) }
                                }
                            } else {
                                Text("Missing").foregroundColor(.orange)
                            }
                        }
                        Footnote(img.role.detail + (img.allocated < img.size && img.exists ? " · \(Format.bytes(img.allocated)) on disk (sparse)" : ""))
                    }
                }
            }
            if let fwID = snapshot?.device.storage.contentFirmwareID {
                InspectorSection("Image Origin") {
                    InfoRow(label: "Content From", value: fwID, mono: true)
                    InfoRow(label: "Built", value: snapshot?.device.storage.builtAt.map(Format.relative) ?? "—")
                }
            }
            if let partitions = snapshot?.partitions, !partitions.isEmpty {
                InspectorSection("eMMC Partitions") {
                    ForEach(partitions, id: \.name) { p in
                        InfoRow(label: p.name, value: Format.bytes(Int64(p.size)), mono: true)
                    }
                }
            }
            InspectorSection("Factory Data (/misc/factory.prop)") {
                if let factoryError = snapshot?.factoryError { Footnote(factoryError) }
                ForEach(snapshot?.factoryProperties ?? []) { p in
                    VStack(alignment: .leading, spacing: 1) {
                        Footnote(p.key)
                        Text(p.value)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelectionEnabled()
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Button("Erase All Content and Settings…") { confirmErase = true }
                    .disabled(active || model.deviceJobs[device.id] != nil)
                Footnote("Rebuilds every image from the firmware. The device keeps its identity and binding keys.")
            }
            .padding(.top, 14)
        }
        .task(id: "\(device.id)\(device.storage.builtAt?.timeIntervalSince1970 ?? 0)\(active)") {
            await model.loadStorageInspection(for: device.id)
        }
        .alert("Erase “\(device.name)”?\n\nAll data on the device is lost: /data, settings, installed watchfaces and apps.", isPresented: $confirmErase) {
            Button("Erase") { model.eraseDevice(device.id) }
            Button("Cancel") {}
        }
    }
}
