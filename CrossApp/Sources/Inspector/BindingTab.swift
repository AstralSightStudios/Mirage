import Foundation
import MirageKit
import SwiftCrossUI

/// AuthKey and the rest of the band's binding state, plus its factory
/// identity, edited as a draft and written into the factory partition.
struct BindingTab: View {
    var model: AppModel
    let device: VirtualDevice
    @State var draft: VirtualDevice?
    @State var revealKeys = false
    @State var newKey = ""
    @State var newValue = ""

    var body: some View {
        let d = draft ?? device
        let changed = draft != nil && draft != device
        let active = model.state(of: device.id).isActive
        let pending = ImageBuilder.factoryProperties(identity: device.identity, binding: device.binding) != device.storage.factoryProperties
        VStack(alignment: .leading, spacing: 0) {
            InspectorSection {
                Toggle("Bound to a phone", isOn: bind(\.binding.bound))
                Footnote(d.binding.bound ? "Boots past setup; a companion app connects with the AuthKey."
                                         : "Boots into the setup wizard, unbound.")
            }
            if d.binding.bound {
                InspectorSection("AuthKey") {
                    TextField("32 hex digits", text: bind(\.binding.authKey))
                        .font(.system(size: 12, design: .monospaced))
                    if !BindInfo.isValidKey(d.binding.authKey) {
                        Text("Must be 32 hexadecimal digits").font(.caption).foregroundColor(.orange)
                    }
                    HStack(spacing: 6) {
                        Button("Generate New Key") { update { $0.binding.authKey = BindInfo.randomKey() } }
                        Spacer()
                        CopyButton(text: d.binding.authKey)
                    }
                    Footnote("The band’s persist.miwear_token_key. Companion apps authenticate with it; a new key means pairing again.")
                }
                InspectorSection("Bind Keys") {
                    row("User ID", bind(\.binding.userID))
                    secretRow("Beacon Key", bind(\.binding.beaconKey))
                    secretRow("IR Key", bind(\.binding.irKey))
                    row("Sequence", bind(\.binding.seqnum))
                    HStack {
                        Toggle("Show keys", isOn: $revealKeys)
                            .toggleStyle(.checkbox)
                        Spacer()
                        Button("Regenerate") {
                            update {
                                $0.binding.beaconKey = BindInfo.randomKey()
                                $0.binding.irKey = BindInfo.randomKey()
                            }
                        }
                    }
                }
            }
            InspectorSection("Factory Identity") {
                row("Device ID", bind(\.identity.did))
                row("Serial", bind(\.identity.serial))
                row("Bluetooth", bind(\.identity.bluetoothAddress))
                HStack {
                    Spacer()
                    Button("Generate New Identity") {
                        if let p = model.profile(device.profileID) {
                            update {
                                let extra = $0.identity.extra
                                $0.identity = FactoryIdentity.generate(for: p)
                                $0.identity.extra = extra
                            }
                        }
                    }
                }
            }
            InspectorSection("Extra Factory Properties") {
                ForEach(d.identity.extra) { p in
                    HStack(spacing: 6) {
                        Text(p.key).font(.system(size: 11.5, design: .monospaced))
                        Spacer()
                        Text(p.value)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.gray)
                            .lineLimit(1)
                        Button("Remove") {
                            update { $0.identity.extra.removeAll { $0.key == p.key } }
                        }
                    }
                }
                HStack(spacing: 6) {
                    TextField("key", text: $newKey)
                    TextField("value", text: $newValue)
                    Button("Add") {
                        let k = newKey.trimmingCharacters(in: .whitespaces)
                        guard !k.isEmpty else { return }
                        let v = newValue
                        update {
                            $0.identity.extra.removeAll { $0.key == k }
                            $0.identity.extra.append(.init(key: k, value: v))
                        }
                        newKey = ""
                        newValue = ""
                    }
                    .disabled(newKey.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let error = validation(d) {
                Text(error).font(.caption).foregroundColor(.orange).padding(.top, 10)
            }
            HStack(spacing: 8) {
                if changed {
                    Button("Revert") { draft = nil }
                }
                Spacer()
                Button(active ? "Save for Next Boot" : "Save") {
                    guard let draft else { return }
                    model.update(draft, rewriteFactory: true)
                    self.draft = nil
                }
                .winUIAccentButton()
                .disabled(!changed || validation(d) != nil)
            }
            .padding(.top, 14)
            if pending && !changed {
                HStack(spacing: 8) {
                    Footnote(active ? "Changes are written into the factory partition after the device shuts down."
                                    : "The factory partition is out of date.")
                    Spacer()
                    if !active {
                        Button("Write Now") { model.applyPendingFactory(device.id) }
                    }
                }
                .padding(.top, 8)
            }
        }
        .onChange(of: device.id) { draft = nil }
        .onChange(of: model.state(of: device.id)) {
            if model.state(of: device.id) == .stopped { model.applyPendingFactory(device.id) }
        }
    }

    private func row(_ title: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 190.0)
        }
    }

    @ViewBuilder
    private func secretRow(_ title: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            if revealKeys {
                TextField(title, text: text)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 190.0)
            } else {
                SecureField(title, text: text)
                    .frame(width: 190.0)
            }
        }
    }

    private func bind<T>(_ kp: WritableKeyPath<VirtualDevice, T>) -> Binding<T> {
        Binding(get: { (draft ?? device)[keyPath: kp] }, set: { v in update { $0[keyPath: kp] = v } })
    }

    private func update(_ f: (inout VirtualDevice) -> Void) {
        var d = draft ?? device
        f(&d)
        draft = d
    }

    private func validation(_ d: VirtualDevice) -> String? {
        do {
            try d.identity.validate()
            try d.binding.validate()
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
