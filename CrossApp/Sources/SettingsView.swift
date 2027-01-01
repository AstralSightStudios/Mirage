import Foundation
import MirageKit
import SwiftCrossUI

struct SettingsView: View {
    var model: AppModel
    @State var tab: SettingsTab = .general

    enum SettingsTab: String, CaseIterable {
        case general = "General", emulator = "Emulator", archives = "Archives"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TabBar(tabs: SettingsTab.allCases, selection: $tab).padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    switch tab {
                    case .general: GeneralSettings(model: model)
                    case .emulator: EmulatorSettings()
                    case .archives: ArchiveSettings()
                    }
                }
                .padding(16)
            }
        }
    }
}

private struct GeneralSettings: View {
    var model: AppModel
    @State var shutdownOnQuit = ShutdownOnQuitPreference.isEnabled
    @Environment(\.chooseFile) var chooseFile
    @Environment(\.revealFile) var revealFile

    var body: some View {
        InspectorSection("Library") {
            Text(model.library.root.path)
                .font(.system(size: 12, design: .monospaced))
                .textSelectionEnabled()
            HStack(spacing: 8) {
                Button("Show Files") { revealFile?(model.library.root) }
                Button("Choose…") {
                    Task {
                        guard let url = await chooseFile(
                            title: "Choose the Mirage Library",
                            defaultButtonLabel: "Choose",
                            allowSelectingFiles: false,
                            allowSelectingDirectories: true
                        ) else { return }
                        model.setLibraryRoot(url)
                    }
                }
            }
            Footnote("Firmware, devices and their storage images live here. eMMC images are sparse but can grow to several GB each, so pick a volume with room.")
        }
        InspectorSection("Quitting") {
            Toggle("Shut down running devices when Mirage quits", isOn: Binding(
                get: { shutdownOnQuit },
                set: { next in
                    shutdownOnQuit = next
                    ShutdownOnQuitPreference.isEnabled = next
                }
            ))
            Footnote("When enabled, closing Mirage asks whether to shut down active devices. Devices left running keep going in the background, and Mirage or miragectl reattaches to them.")
        }
    }
}

private struct EmulatorSettings: View {
    @State var custom = MirageLibrary.defaults.string(forKey: QEMULocator.overrideKey) ?? ""
    @State var version = ""
    @State var boards: [String] = []
    @State var candidates = QEMULocator.candidates()

    var body: some View {
        let located = QEMULocator.locate()
        InspectorSection("QEMU") {
            ForEach(candidates) { c in
                HStack(alignment: .top, spacing: 8) {
                    StateDot(active: c.exists && c.url == located, busy: c.exists && c.url != located)
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.title).font(Font.body.emphasized(c.url == located))
                        Text(c.url.path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.gray)
                            .textSelectionEnabled()
                    }
                    Spacer()
                    Footnote(c.exists ? (c.url == located ? "Active" : "Available") : "Missing")
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("Custom qemu-system-arm path", text: $custom)
                Button("Apply") {
                    MirageLibrary.setPreference(custom, forKey: QEMULocator.overrideKey)
                    candidates = QEMULocator.candidates()
                    load()
                }
                .winUIAccentButton()
            }
            if !version.isEmpty {
                Divider()
                InfoRow(label: "Version", value: version)
                VStack(alignment: .leading, spacing: 2) {
                    Footnote("Supported Boards")
                    Text(boards.joined(separator: ", "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.gray)
                        .textSelectionEnabled()
                }
            }
        }
        .onAppear { load() }
    }

    private func load() {
        Task {
            let info = await Task.detached { () -> (String, [String])? in
                guard let q = QEMULocator.locate() else { return nil }
                return (QEMULocator.version(of: q) ?? "?", QEMULocator.boards(of: q))
            }.value
            version = info?.0 ?? ""
            boards = info?.1 ?? []
        }
    }
}

private struct ArchiveSettings: View {
    @State var token = MirageLibrary.defaults.string(forKey: FirmwareArchiveClient.tokenKey) ?? ""
    @State var saved = false

    var body: some View {
        InspectorSection("MiWear Firmware Archives") {
            InfoRow(label: "Repository", value: FirmwareArchiveClient.repository, mono: true, copyable: true)
            HStack(spacing: 8) {
                Text("GitHub token")
                SecureField("Optional", text: $token)
                    .onSubmit(perform: save)
                Button(saved ? "Saved" : "Save") { save() }
                    .winUIAccentButton()
            }
            Footnote("Releases are listed through the GitHub API, which allows 60 requests an hour without a token. Any token works (no scopes needed). Downloads don’t count against the limit.")
        }
    }

    private func save() {
        MirageLibrary.setPreference(token, forKey: FirmwareArchiveClient.tokenKey)
        saved = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            saved = false
        }
    }
}
