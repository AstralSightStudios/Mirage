import Foundation
import MirageKit
import SwiftCrossUI

/// Cached NSH builtins per device, parsed from `help`.
@MainActor
final class BuiltinCatalog {
    static let shared = BuiltinCatalog()
    private var byDevice: [UUID: [String]] = [:]

    func commands(for session: DeviceSession) -> [String] {
        byDevice[session.deviceID] ?? []
    }

    func load(for session: DeviceSession) async -> [String] {
        if let existing = byDevice[session.deviceID], !existing.isEmpty { return existing }
        guard let out = try? await session.execute("help", timeout: 8) else { return [] }
        let words = Self.parseHelp(out)
        byDevice[session.deviceID] = words
        return words
    }

    static func parseHelp(_ text: String) -> [String] {
        var out: [String] = []
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasSuffix(":") || t.hasPrefix("help usage") { continue }
            for w in t.split(separator: " ") where w.count > 1 && w.allSatisfy({ $0.isLetter || $0.isNumber || "_-.".contains($0) }) {
                out.append(String(w))
            }
        }
        return Array(Set(out)).sorted()
    }
}

/// Persistent NSH command history shared across console panes.
@MainActor
enum CommandHistoryStore {
    private static let key = "MirageCommandHistory"

    static func load() -> [String] {
        guard let data = MirageLibrary.defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return list
    }

    static func save(_ items: [String]) {
        if let data = try? JSONEncoder().encode(Array(items.suffix(200))) {
            MirageLibrary.setPreference(data, forKey: key)
        }
    }
}

/// The device's console: NSH output with command history/completion,
/// filterable command palette, and auto-following boot / QEMU logs.
struct ConsolePane: View {
    var model: AppModel
    let device: VirtualDevice
    var paneHeight: Binding<Double>? = nil
    @State var tab: ConsoleTab = .shell
    @State var showCommands = true
    @State var followShell = true
    @State var shellOutput = ""
    @Environment(\.openWindow) var openWindow
    var poppedOut = false

    enum ConsoleTab: String, CaseIterable {
        case shell = "Shell", boot = "Console Log", qemu = "QEMU Log"
    }

    var body: some View {
        let session = model.session(device.id)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TabBar(tabs: ConsoleTab.allCases, selection: $tab)
                HStack(spacing: 5) {
                    StateDot(active: shellReady(session), busy: shellInjecting(session))
                    Text(shellBadge(session)).font(.caption).foregroundColor(.gray)
                }
                Spacer()
                if tab == .shell {
                    Toggle("Follow", isOn: $followShell)
                        .toggleStyle(.checkbox)
                    CopyButton(text: shellOutput, label: "Copy All")
                    Button("Clear") { shellOutput = "" }
                    Toggle("Commands", isOn: $showCommands)
                        .toggleStyle(.button)
                }
                if !poppedOut {
                    Button("Open in Window") { openWindow(id: "console") }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            switch tab {
            case .shell:
                ShellView(
                    session: session,
                    output: $shellOutput,
                    follow: $followShell,
                    showCommands: showCommands
                )
            case .boot:
                LogFileView(url: model.library.paths(for: device).consoleLog)
            case .qemu:
                LogFileView(url: model.library.paths(for: device).qemuLog,
                            extra: model.library.paths(for: device).stdoutLog)
            }
        }
    }

    private func shellReady(_ session: DeviceSession) -> Bool {
        if case .ready = session.shell { return true }
        return false
    }

    private func shellInjecting(_ session: DeviceSession) -> Bool {
        if case .injecting = session.shell { return true }
        return false
    }

    private func shellBadge(_ session: DeviceSession) -> String {
        switch session.shell {
        case .ready(let pid): return "NSH · task \(pid)"
        case .injecting: return "Starting shell…"
        case .failed(let m): return "Shell unavailable: \(m)"
        case .unavailable: return session.state.isActive ? "Shell unavailable" : "Not running"
        case .disabled: return "Shell off"
        }
    }
}

/// The selected device's console in its own window.
struct ConsoleWindow: View {
    var model: AppModel

    var body: some View {
        if let device = model.device(model.selection) {
            ConsolePane(model: model, device: device, poppedOut: true)
        } else {
            Text("No device selected").foregroundColor(.gray).padding()
        }
    }
}

/// Console output collected between screen updates.
@MainActor
final class ConsoleBuffer {
    var text = ""
    var changed = false

    func append(_ data: Data) {
        var chunk = String(decoding: data, as: UTF8.self)
        chunk = chunk.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "")
        text += NSHOutput.strip(chunk)
        if text.count > 200_000 { text = String(text.suffix(150_000)) }
        changed = true
    }
}

struct ShellView: View {
    let session: DeviceSession
    @Binding var output: String
    @Binding var follow: Bool
    let showCommands: Bool
    @State var command = ""
    @State var history: [String] = CommandHistoryStore.load()
    @State var historyCursor: Int?
    @State var builtins: [String] = []
    @State var filter = ""

    static let common: [(String, String)] = [
        ("ps", "Tasks"),
        ("free", "Memory"),
        ("df -h", "File systems"),
        ("uptime", "Uptime"),
        ("uname -a", "Version"),
        ("ls /data", "List /data"),
        ("mount", "Mounts"),
        ("ifconfig", "Network"),
        ("dmesg", "Kernel log"),
        ("getprop", "Properties"),
    ]

    var body: some View {
        let ready: Bool = { if case .ready = session.shell { return true } else { return false } }()
        let filteredCommon = Self.common.filter { cmd, title in
            filter.isEmpty || cmd.localizedCaseInsensitiveContains(filter) || title.localizedCaseInsensitiveContains(filter)
        }
        let filteredBuiltins = builtins.filter {
            filter.isEmpty || $0.localizedCaseInsensitiveContains(filter)
        }

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    Text(output.isEmpty ? "No output yet." : output)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(Color(white: 0.90))
                        .textSelectionEnabled()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .mirageAutoScroll(trigger: output.count, enabled: follow)
                .background(Color(white: 0.08))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                HStack(spacing: 6) {
                    Text(">").foregroundColor(ready ? .green : .gray)
                    TextField("Run an NSH command (↑/↓ history, Tab complete)", text: $command)
                        .mirageCommandKeys(
                            onUp: { stepHistory(-1) },
                            onDown: { stepHistory(1) },
                            onTab: { completeCommand() }
                        )
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(perform: run)
                        .disabled(!ready)
                    Button("Run") { run() }
                        .winUIAccentButton()
                        .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty || !ready)
                    Button("Ctrl-C") { session.sendConsole(Data([3])) }
                        .disabled(!session.state.isActive)
                }
                .padding(6)
            }

            if showCommands {
                Divider()
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        TextField("Filter commands", text: $filter)
                        if !filter.isEmpty {
                            Button("Clear") { filter = "" }
                        }
                    }
                    .padding(8)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            Footnote("COMMON")
                            ForEach(filteredCommon.map(CommandItem.init)) { item in
                                Button("\(item.title) (\(item.command))") {
                                    session.run(item.command)
                                }
                                .disabled(!ready)
                            }
                            Divider()
                            HStack {
                                Footnote("BUILTINS")
                                Spacer()
                                if builtins.isEmpty {
                                    Button("Load") {
                                        Task { builtins = await BuiltinCatalog.shared.load(for: session) }
                                    }
                                    .disabled(!ready)
                                }
                            }
                            ForEach(filteredBuiltins.map { CommandItem(($0, $0)) }) { item in
                                Button(item.title) { session.run(item.command) }
                                    .disabled(!ready)
                            }
                            if !history.isEmpty {
                                Divider()
                                Footnote("HISTORY")
                                ForEach(Array(history.reversed().prefix(15)).map { CommandItem(($0, $0)) }) { item in
                                    Button(item.title) { command = item.command }
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(width: 220.0)
            }
        }
        .onAppear {
            builtins = BuiltinCatalog.shared.commands(for: session)
        }
        .task(id: session.deviceID) {
            builtins = BuiltinCatalog.shared.commands(for: session)
            let buffer = ConsoleBuffer()
            buffer.text = output
            let token = session.observeConsole { data in MainActor.assumeIsolated { buffer.append(data) } }
            while !Task.isCancelled {
                if output.isEmpty && !buffer.text.isEmpty {
                    buffer.text = ""
                    buffer.changed = false
                }
                if buffer.changed {
                    buffer.changed = false
                    output = buffer.text
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            session.removeObserver(token)
        }
    }

    private func run() {
        let cmd = command.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        session.run(cmd)
        history.removeAll { $0 == cmd }
        history.append(cmd)
        CommandHistoryStore.save(history)
        historyCursor = nil
        command = ""
    }

    private func stepHistory(_ delta: Int) {
        guard !history.isEmpty else { return }
        let idx = max(0, min(history.count, (historyCursor ?? history.count) + delta))
        historyCursor = idx
        command = idx < history.count ? history[idx] : ""
    }

    private func completeCommand() {
        let prefix = command.trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty else { return }
        let candidates = BuiltinCatalog.shared.commands(for: session) + history.reversed()
        if let match = candidates.first(where: { $0.hasPrefix(prefix) && $0 != prefix }) {
            command = match
        }
    }
}

struct CommandItem: Identifiable {
    var id: String { command }
    let command: String
    let title: String

    init(_ pair: (String, String)) {
        command = pair.0
        title = pair.1
    }
}

/// Follows a log file (its last 400 kB) with native Follow checkbox & auto-scroll.
struct LogFileView: View {
    let url: URL
    var extra: URL?
    @State var text = ""
    @State var follow = true
    @Environment(\.revealFile) var revealFile

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(text.isEmpty ? "No output yet." : text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(Color(white: 0.86))
                    .textSelectionEnabled()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .mirageAutoScroll(trigger: text.count, enabled: follow)
            .background(Color(white: 0.08))
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 8) {
                Footnote(url.path)
                Spacer()
                Toggle("Follow", isOn: $follow)
                    .toggleStyle(.checkbox)
                CopyButton(text: text, label: "Copy Log")
                Button("Show File") { revealFile?(url) }
            }
            .padding(6)
        }
        .task(id: url) {
            while !Task.isCancelled {
                let t = Self.read(url, extra: extra)
                if t != text { text = t }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    static func read(_ url: URL, extra: URL?) -> String {
        func tail(_ u: URL) -> String {
            guard let fh = try? FileHandle(forReadingFrom: u) else { return "" }
            defer { try? fh.close() }
            let size = (try? fh.seekToEnd()) ?? 0
            let start = size > 400_000 ? size - 400_000 : 0
            try? fh.seek(toOffset: start)
            let d = (try? fh.readToEnd()) ?? Data()
            return NSHOutput.strip(String(decoding: d, as: UTF8.self))
        }
        var s = tail(url)
        if let extra {
            let e = tail(extra)
            if !e.isEmpty { s = e + (s.isEmpty ? "" : "\n" + s) }
        }
        return s
    }
}
