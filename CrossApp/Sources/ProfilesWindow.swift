import Foundation
import MirageKit
import SwiftCrossUI

/// Device profiles: built-in boards and user variants of them.
struct ProfilesWindow: View {
    var model: AppModel
    @State var selection: String?
    @State var boards: [String] = []

    var body: some View {
        let ordered = model.profiles.filter(\.builtin) + model.profiles.filter { !$0.builtin }
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    List(ordered, selection: $selection) { p in
                        HStack(spacing: 8) {
                            DeviceGlyph(profile: p, size: 26, active: true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name + (p.builtin ? "" : " (custom)")).lineLimit(1)
                                Footnote("\(p.id) · \(p.chip)")
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                Menu("New Profile") {
                    ForEach(model.profiles) { p in
                        Button("Based on \(p.name)") { duplicate(p) }
                    }
                }
            }
            .padding(10)
            .frame(minWidth: 260)
        } detail: {
            if let p = model.profile(selection ?? "") {
                ProfileEditor(model: model, profile: p, boards: boards, onDuplicate: { duplicate(p) })
            } else {
                ContentUnavailableView {
                    Text("Select a Profile")
                }
            }
        }
        .onAppear {
            if selection == nil { selection = model.profiles.first?.id }
            Task {
                let detected = await Task.detached {
                    QEMULocator.locate().map(QEMULocator.boards) ?? []
                }.value
                boards = detected
            }
        }
    }

    private func duplicate(_ p: DeviceProfile) {
        var c = p
        var n = 1
        repeat {
            c.id = "\(p.id)-custom\(n == 1 ? "" : String(n))"
            n += 1
        } while model.profile(c.id) != nil
        c.name = "\(p.name) (Custom)"
        c.builtin = false
        model.saveProfile(c)
        selection = c.id
    }
}

private struct ProfileEditor: View {
    var model: AppModel
    let profile: DeviceProfile
    let boards: [String]
    let onDuplicate: () -> Void
    @State var p: DeviceProfile?
    @State var prefixes = ""
    @State var emmcRomfs = ""
    @State var confirmDelete = false
    @Environment(\.self) var environment

    static let placementTitles: [(DeviceProfile.HardwareButton.Placement, String)] = [
        (.crown, "Crown"),
        (.rightUpper, "Right, upper"),
        (.rightLower, "Right, lower"),
        (.left, "Left"),
    ]

    static let massStorageKinds = ["None", "SPI NAND", "eMMC"]
    static let diskVersions: [(UInt32, String)] = [
        (0x0002_0000, "2.0"),
        (0x0002_0001, "2.1"),
    ]

    var body: some View {
        let locked = profile.builtin
        let edited = Binding(get: { p ?? profile }, set: { p = $0 })
        let current = p ?? profile
        let boardChoices = Array(Set(boards + [current.qemuBoard])).sorted()
        let maxRadius = max(0.0, Double(min(current.screen.width, current.screen.height) / 2))

        VStack(spacing: 0) {
            HStack(spacing: 14) {
                DeviceGlyph(profile: current, size: 52, active: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(current.name).font(.title2).emphasized()
                    Footnote(current.notes.isEmpty ? "\(current.chip) · board \(current.qemuBoard)" : current.notes)
                    if locked {
                        HStack(spacing: 8) {
                            Footnote("Built-in profiles mirror the boards in qemu-miwear.")
                            Button("Duplicate to Customize") { onDuplicate() }
                                .winUIAccentButton()
                        }
                    }
                }
                Spacer()
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    InspectorSection("Identity") {
                        field("Name", edited.name)
                        InfoRow(label: "Identifier", value: current.id, mono: true)
                        HStack {
                            Text("Family")
                            Spacer()
                            Picker(of: DeviceProfile.Family.allCases.map(\.title), selection: Binding(
                                get: { current.family.title },
                                set: { t in
                                    if let f = DeviceProfile.Family.allCases.first(where: { $0.title == t }) {
                                        p = with(current) { $0.family = f }
                                    }
                                }
                            ))
                        }
                        field("Firmware products", $prefixes)
                        HStack(spacing: 8) {
                            ColorPicker("Accent", selection: Binding(
                                get: { Color(hex: current.accent) ?? .blue },
                                set: { c in p = with(current) { $0.accent = c.hexString(in: environment) } }
                            ), supportsOpacity: false)
                            TextField("#7B8CFF", text: edited.accent)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 96.0)
                        }
                        field("Notes", edited.notes)
                    }

                    InspectorSection("Emulator") {
                        field("Chip (CHIP=)", edited.chip)
                        if !boards.isEmpty {
                            HStack {
                                Text("QEMU board")
                                Spacer()
                                Picker(of: boardChoices, selection: Binding(
                                    get: { current.qemuBoard },
                                    set: { board in
                                        if let board {
                                            p = with(current) { $0.qemuBoard = board }
                                        }
                                    }
                                ))
                            }
                        } else {
                            field("QEMU board", edited.qemuBoard)
                        }
                        numberField("Console UART", edited.consoleUART)
                        numberField("UARTs", edited.uartCount)
                    }

                    InspectorSection("Display") {
                        numberField("Width", edited.screen.width)
                        numberField("Height", edited.screen.height)
                        Toggle("Round screen (circle)", isOn: Binding(
                            get: { current.screen.shape == .circle },
                            set: { round in p = with(current) { $0.screen.shape = round ? .circle : .roundedRect } }
                        ))
                        if current.screen.shape == .roundedRect {
                            HStack(spacing: 8) {
                                Text("Corner radius")
                                Slider(value: edited.screen.cornerRadius, in: 0.0...max(1.0, maxRadius))
                                    .frame(maxWidth: .infinity)
                                Text("\(Int(current.screen.cornerRadius.rounded())) px")
                                    .font(.caption)
                                    .foregroundColor(.gray)
                                    .frame(width: 48.0)
                            }
                        }
                    }

                    InspectorSection("Hardware Buttons") {
                        if current.buttons.isEmpty {
                            Footnote("No physical buttons configured.")
                        }
                        ForEach(current.buttons) { b in
                            HStack(spacing: 6) {
                                TextField("Title", text: Binding(
                                    get: { b.title },
                                    set: { v in updateButton(b.id, in: current) { $0.title = v } }
                                ))
                                .frame(width: 120.0)
                                TextField("qcode", text: Binding(
                                    get: { b.qcode },
                                    set: { v in updateButton(b.id, in: current) { $0.qcode = v } }
                                ))
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 84.0)
                                Picker(of: Self.placementTitles.map(\.1), selection: Binding(
                                    get: { Self.placementTitles.first { $0.0 == b.placement }?.1 ?? "Right, lower" },
                                    set: { title in
                                        if let match = Self.placementTitles.first(where: { $0.1 == title }) {
                                            updateButton(b.id, in: current) { $0.placement = match.0 }
                                        }
                                    }
                                ))
                                Spacer()
                                Button("Remove") {
                                    p = with(current) { $0.buttons.removeAll { $0.id == b.id } }
                                }
                            }
                        }
                        Button("Add Button") {
                            p = with(current) {
                                $0.buttons.append(.init(id: UUID().uuidString, title: "Button", qcode: "home",
                                                        placement: .rightLower, symbol: "button.horizontal.top.press"))
                            }
                        }
                        Footnote("The key codes the board’s gpio-keys device listens for (hw/arm/bes_board.c).")
                    }

                    InspectorSection("Storage") {
                        Toggle("Persistent boot NOR (flash-image)", isOn: edited.storage.mainNOR)
                        Toggle("Sensor hub NOR", isOn: Binding(
                            get: { current.storage.sensorNORSize != nil },
                            set: { on in p = with(current) { $0.storage.sensorNORSize = on ? 0x80_0000 : nil } }
                        ))
                        if let sensorSize = current.storage.sensorNORSize {
                            numberField("Sensor NOR size (bytes)", Binding(
                                get: { sensorSize },
                                set: { v in p = with(current) { $0.storage.sensorNORSize = max(0x10_0000, v) } }
                            ))
                        }
                        Divider()
                        HStack {
                            Text("Mass storage")
                            Spacer()
                            Picker(of: Self.massStorageKinds, selection: Binding(
                                get: {
                                    if current.storage.nand != nil { return "SPI NAND" }
                                    if current.storage.emmc != nil { return "eMMC" }
                                    return "None"
                                },
                                set: { kind in
                                    p = with(current) {
                                        switch kind {
                                        case "SPI NAND":
                                            $0.storage.nand = $0.storage.nand ?? DeviceProfile.p67.storage.nand
                                            $0.storage.emmc = nil
                                        case "eMMC":
                                            $0.storage.emmc = $0.storage.emmc ?? DeviceProfile.q63.storage.emmc
                                            $0.storage.nand = nil
                                            emmcRomfs = ($0.storage.emmc?.romfs ?? []).joined(separator: ", ")
                                        default:
                                            $0.storage.nand = nil
                                            $0.storage.emmc = nil
                                        }
                                    }
                                }
                            ))
                        }

                        if let nand = current.storage.nand {
                            field("Resource image", Binding(
                                get: { nand.resourceImage },
                                set: { v in p = with(current) { $0.storage.nand?.resourceImage = v } }
                            ))
                            numberField("Blocks", Binding(
                                get: { nand.blocks },
                                set: { v in p = with(current) { $0.storage.nand?.blocks = max(1, v) } }
                            ))
                            numberField("Pages / block", Binding(
                                get: { nand.pagesPerBlock },
                                set: { v in p = with(current) { $0.storage.nand?.pagesPerBlock = max(1, v) } }
                            ))
                            numberField("Page size (bytes)", Binding(
                                get: { nand.pageSize },
                                set: { v in p = with(current) { $0.storage.nand?.pageSize = max(256, v) } }
                            ))
                            numberField("OOB size (bytes)", Binding(
                                get: { nand.oobSize },
                                set: { v in p = with(current) { $0.storage.nand?.oobSize = max(0, v) } }
                            ))
                        }

                        if let emmc = current.storage.emmc {
                            numberField("eMMC size (GiB)", Binding(
                                get: { emmc.sizeGiB },
                                set: { v in p = with(current) { $0.storage.emmc?.sizeGiB = max(1, min(64, v)) } }
                            ))
                            field("romfs partitions (comma)", $emmcRomfs)
                            Footnote("Blank auto-formatted partitions")
                            ForEach(Array(emmc.blank.enumerated()), id: \.offset) { idx, blank in
                                HStack(spacing: 6) {
                                    TextField("Partition", text: Binding(
                                        get: { blank.name },
                                        set: { v in
                                            p = with(current) {
                                                guard $0.storage.emmc != nil, idx < $0.storage.emmc!.blank.count else { return }
                                                $0.storage.emmc!.blank[idx].name = v
                                            }
                                        }
                                    ))
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 140.0)
                                    TextField("MiB", value: Binding(
                                        get: { blank.mib },
                                        set: { v in
                                            p = with(current) {
                                                guard $0.storage.emmc != nil, idx < $0.storage.emmc!.blank.count else { return }
                                                $0.storage.emmc!.blank[idx].mib = max(1, v)
                                            }
                                        }
                                    ))
                                    .frame(width: 80.0)
                                    Footnote("MiB")
                                    Spacer()
                                    Button("Remove") {
                                        p = with(current) {
                                            guard $0.storage.emmc != nil, idx < $0.storage.emmc!.blank.count else { return }
                                            $0.storage.emmc!.blank.remove(at: idx)
                                        }
                                    }
                                }
                            }
                            Button("Add Blank Partition") {
                                p = with(current) {
                                    $0.storage.emmc?.blank.append(.init(name: "extra", mib: 64))
                                }
                            }
                        }
                    }

                    InspectorSection("Factory Partition (littlefs)") {
                        HStack {
                            Text("Flash")
                            Spacer()
                            Picker(of: FactoryPartition.Flash.allCases.map(\.title), selection: Binding(
                                get: { current.storage.factory.flash.title },
                                set: { title in
                                    if let f = FactoryPartition.Flash.allCases.first(where: { $0.title == title }) {
                                        p = with(current) { $0.storage.factory.flash = f }
                                    }
                                }
                            ))
                        }
                        numberField("Offset (bytes)", edited.storage.factory.offset)
                        numberField("Block size (bytes)", edited.storage.factory.blockSize)
                        numberField("Blocks", edited.storage.factory.blockCount)
                        numberField("I/O size (bytes)", edited.storage.factory.ioSize)
                        HStack {
                            Text("On-disk version")
                            Spacer()
                            Picker(of: Self.diskVersions.map(\.1), selection: Binding(
                                get: { Self.diskVersions.first { $0.0 == current.storage.factory.diskVersion }?.1 ?? "2.0" },
                                set: { label in
                                    if let match = Self.diskVersions.first(where: { $0.1 == label }) {
                                        p = with(current) { $0.storage.factory.diskVersion = match.0 }
                                    }
                                }
                            ))
                        }
                    }

                    InspectorSection("Generated Identities") {
                        field("Device ID prefix", edited.defaults.didPrefix)
                        field("Serial prefix", edited.defaults.psnPrefix)
                    }
                }
                .padding(16)
                .disabled(locked)
            }

            if !locked {
                Divider()
                HStack(spacing: 8) {
                    Button("Delete Profile…") { confirmDelete = true }
                    Spacer()
                    Button("Revert") { reset() }
                    Button("Save") {
                        var q = current
                        q.productPrefixes = prefixes.split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        if q.storage.emmc != nil {
                            q.storage.emmc?.romfs = emmcRomfs.split(separator: ",")
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                        }
                        model.saveProfile(q)
                        p = nil
                    }
                    .winUIAccentButton()
                }
                .padding(12)
            }
        }
        .onAppear { reset() }
        .onChange(of: profile.id) { reset() }
        .alert("Delete \(current.name)?", isPresented: $confirmDelete) {
            Button("Delete") { model.deleteProfile(current.id) }
            Button("Cancel") {}
        }
    }

    private func reset() {
        p = nil
        prefixes = profile.productPrefixes.joined(separator: ", ")
        emmcRomfs = (profile.storage.emmc?.romfs ?? []).joined(separator: ", ")
    }

    private func updateButton(_ id: String, in base: DeviceProfile, _ edit: (inout DeviceProfile.HardwareButton) -> Void) {
        p = with(base) { profile in
            guard let i = profile.buttons.firstIndex(where: { $0.id == id }) else { return }
            edit(&profile.buttons[i])
        }
    }

    private func with(_ base: DeviceProfile, _ f: (inout DeviceProfile) -> Void) -> DeviceProfile {
        var c = base
        f(&c)
        return c
    }

    private func field(_ title: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text).frame(width: 280.0)
        }
    }

    private func numberField(_ title: String, _ value: Binding<Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, value: value).frame(width: 120.0)
        }
    }
}
