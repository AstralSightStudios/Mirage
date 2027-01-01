import Foundation
import MirageKit
import SwiftCrossUI

struct NewDeviceView: View {
    var model: AppModel
    var initialFirmware: String?
    @State var firmwareID: String?
    @State var profileID: String?
    @State var name = ""
    @State var binding = BindInfo.generate()
    @State var options = RuntimeOptions()
    @State var identity: FactoryIdentity?
    @State var identityFor: String?
    @State var showAdvanced = false
    @Environment(\.dismiss) var dismiss
    @Environment(\.openWindow) var openWindow
    @Environment(\.chooseFile) var chooseFile

    var body: some View {
        let firmware = firmwareID.flatMap(model.firmware)
        let candidates = firmware.map { fw in model.profiles.filter { $0.runs(fw) } } ?? []
        let profile = candidates.first { $0.id == profileID } ?? candidates.first
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                firmwareList
                    .frame(width: 310.0)
                    .frame(maxHeight: .infinity)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let firmware, let profile {
                            HStack(spacing: 12) {
                                DeviceGlyph(profile: profile, size: 46, active: true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(firmware.marketingName).font(.headline)
                                    Footnote("HyperOS \(firmware.version) · \(profile.chip.uppercased()) · \(profile.storage.kindTitle)")
                                }
                            }
                            .padding(.bottom, 4)

                            InspectorSection("Device") {
                                HStack {
                                    Text("Name")
                                    Spacer()
                                    TextField(firmware.marketingName, text: $name).frame(width: 240.0)
                                }
                                if candidates.count > 1 {
                                    HStack {
                                        Text("Profile")
                                        Spacer()
                                        Picker(of: candidates.map(\.name), selection: Binding(
                                            get: { profile.name },
                                            set: { n in profileID = candidates.first { $0.name == n }?.id }))
                                    }
                                } else {
                                    InfoRow(label: "Profile", value: profile.name)
                                }
                            }

                            InspectorSection("Binding") {
                                Toggle("Bound to a phone", isOn: $binding.bound)
                                if binding.bound {
                                    HStack(spacing: 6) {
                                        Text("AuthKey")
                                        TextField("32 hex digits", text: $binding.authKey)
                                            .font(.system(size: 12, design: .monospaced))
                                        Button("Generate") { binding.authKey = BindInfo.randomKey() }
                                    }
                                }
                                Footnote(binding.bound
                                         ? "The device starts out already bound, so a companion app can connect with this AuthKey."
                                         : "The device starts in the setup wizard. Offline first-time binding isn’t possible with this firmware.")
                            }

                            InspectorSection("Boot") {
                                Toggle("NuttX shell on the console", isOn: $options.shell)
                                Toggle("Bluetooth bridge for companion apps", isOn: $options.bluetoothBridge)
                            }

                            if let id = identity {
                                Toggle("Customize Factory Identity", isOn: $showAdvanced)
                                    .toggleStyle(.checkbox)
                                    .padding(.top, 6)
                                if showAdvanced {
                                    InspectorSection("Factory Identity") {
                                        identityRow("Device ID", Binding(get: { id.did }, set: { v in identity?.did = v }))
                                        identityRow("Serial", Binding(get: { id.serial }, set: { v in identity?.serial = v }))
                                        identityRow("Bluetooth", Binding(get: { id.bluetoothAddress }, set: { v in identity?.bluetoothAddress = v }))
                                    }
                                }
                            }
                        } else {
                            Text("Choose a Firmware").font(.headline)
                            Footnote("Pick an official firmware package on the left, import a file or unpacked folder, or download one from MiWear Firmware Archives.")
                        }
                    }
                    .padding(16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 8) {
                Button("Import File…") { importPackage(directory: false) }
                Button("Import Folder…") { importPackage(directory: true) }
                Button("Firmware Archives…") {
                    openWindow(id: "archives")
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create") {
                    guard let firmware, let profile else { return }
                    model.createDevice(name: name, firmware: firmware, profile: profile, binding: binding,
                                       options: options, identity: identity ?? FactoryIdentity.generate(for: profile))
                    dismiss()
                }
                .winUIAccentButton()
                .disabled(firmware == nil || profile == nil || (binding.bound && !BindInfo.isValidKey(binding.authKey)))
            }
            .padding(12)
        }
        .frame(width: 820.0, height: 580.0)
        .onAppear {
            firmwareID = initialFirmware ?? model.firmwares.first(where: { fw in model.profiles.contains { $0.runs(fw) } })?.id
        }
        .onChange(of: profile?.id ?? "", initial: true) {
            guard identityFor != profile?.id else { return }
            identityFor = profile?.id
            identity = profile.map { FactoryIdentity.generate(for: $0) }
        }
    }

    private var firmwareList: some View {
        let sortedFirmwares = model.firmwares.sorted { a, b in
            let ra = model.profiles.contains { $0.runs(a) }
            let rb = model.profiles.contains { $0.runs(b) }
            if ra != rb { return ra }
            if a.marketingName != b.marketingName { return a.marketingName < b.marketingName }
            return a.version.compare(b.version, options: .numeric) == .orderedDescending
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Firmware").font(.headline).padding(.horizontal, 10).padding(.top, 10)
            ScrollView {
                List(sortedFirmwares, selection: Binding(
                    get: { firmwareID },
                    set: { id in
                        if let id, let fw = model.firmware(id), model.profiles.contains(where: { $0.runs(fw) }) {
                            firmwareID = id
                            profileID = nil
                        }
                    }
                )) { fw in
                    let runs = model.profiles.contains { $0.runs(fw) }
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(fw.marketingName) · HyperOS \(fw.version)")
                                .foregroundColor(runs ? Color.adaptive(light: .black, dark: .white) : .gray)
                                .lineLimit(1)
                            Footnote(fw.product)
                        }
                        Spacer()
                        if !runs {
                            Text("No profile").font(.caption).foregroundColor(.orange)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            ForEach(model.archive.importsInProgress.map { ImportRow(path: $0.0, transfer: $0.1) }) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(URL(fileURLWithPath: row.path).lastPathComponent).font(.caption).lineLimit(1)
                    ProgressView(value: row.transfer.progress)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            }
        }
    }

    private func identityRow(_ title: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 220.0)
        }
    }

    private func importPackage(directory: Bool) {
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

/// An import in progress, for ForEach.
struct ImportRow: Identifiable {
    var id: String { path }
    let path: String
    let transfer: ArchiveModel.Transfer
}
