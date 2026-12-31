import Foundation
import MirageKit
import SwiftCrossUI

/// The selected device's files: the live tree while it runs, its storage
/// images while it is shut down (see FileBrowser).
struct FilesWindow: View {
    var model: AppModel

    var body: some View {
        if let device = model.device(model.selection) {
            FilesView(model: model, device: device, browser: FileBrowsers.browser(for: device.id, model: model))
        } else {
            Text("No device selected").foregroundColor(.gray).padding()
        }
    }
}

/// One browser per device, kept while the window switches between them.
@MainActor
enum FileBrowsers {
    private static var all: [UUID: FileBrowser] = [:]

    static func browser(for id: UUID, model: AppModel) -> FileBrowser {
        if let b = all[id] { return b }
        let b = FileBrowser(deviceID: id, model: model)
        all[id] = b
        return b
    }
}

struct SourceItem: Identifiable {
    var id: String { source.id }
    var title: String
    var detail: String
    var source: FileBrowser.Source
}

enum Naming: Equatable {
    case newFolder
    case rename(GuestEntry)
}

struct FilesView: View {
    var model: AppModel
    let device: VirtualDevice
    var browser: FileBrowser
    @State var naming: Naming?
    @State var name = ""
    @State var confirmDelete = false
    @Environment(\.chooseFile) var chooseFile
    @Environment(\.chooseFileSaveDestination) var chooseSaveDestination
    @Environment(\.openURL) var openURL

    var body: some View {
        let session = model.session(device.id)
        let profile = model.profile(device.profileID)
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    DeviceGlyph(profile: profile, size: 26, active: session.state.isActive)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name).emphasized().lineLimit(1)
                        Footnote(browser.live ? "Live via NSH" : "Offline Storage")
                    }
                }
                ScrollView {
                    List(sources, selection: Binding(get: { browser.source?.id }, set: { id in
                        guard let id, let item = sources.first(where: { $0.id == id }) else { return }
                        Task { await browser.select(item.source) }
                    })) { item in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).lineLimit(1)
                            Footnote(item.detail)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                if case .image(let imageName)? = browser.source {
                    Button("Close “\(imageName)”") {
                        Task { await browser.closeImage(imageName) }
                    }
                }
            }
            .padding(10)
            .frame(minWidth: 230)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                toolbar
                Divider()
                HStack(spacing: 8) {
                    StateDot(active: browser.live && browser.notice == nil, busy: browser.notice != nil)
                    Footnote(browser.notice ?? modeText)
                    Spacer()
                    if !browser.entries.isEmpty {
                        if browser.selection.count == browser.entries.count {
                            Button("Clear Selection") { browser.selection = [] }
                        } else {
                            Button("Select All") { browser.selection = Set(browser.entries.map(\.id)) }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                if let naming {
                    Divider()
                    HStack(spacing: 8) {
                        Text(naming == .newFolder ? "New Folder:" : "Rename:").emphasized()
                        TextField(naming == .newFolder ? "Folder name" : "New name", text: $name)
                            .onSubmit(perform: commitName)
                            .frame(width: 280.0)
                        Button(naming == .newFolder ? "Create" : "Rename") { commitName() }
                            .winUIAccentButton()
                            .disabled(name.isEmpty || name.contains("/"))
                        Button("Cancel") { self.naming = nil }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                Divider()
                // Column header
                HStack(spacing: 8) {
                    Text("").frame(width: 28.0)
                    Text("Name").font(.caption).emphasized().foregroundColor(.gray)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Size").font(.caption).emphasized().foregroundColor(.gray)
                        .frame(width: 84.0, alignment: .trailing)
                    Text("Permissions").font(.caption).emphasized().foregroundColor(.gray)
                        .frame(width: 100.0, alignment: .leading)
                    Text("Modified").font(.caption).emphasized().foregroundColor(.gray)
                        .frame(width: 140.0, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                Divider()

                ZStack {
                    if browser.loading && browser.entries.isEmpty {
                        ProgressView()
                    } else if browser.entries.isEmpty && browser.source != nil && browser.notice == nil {
                        Text("Empty Folder").foregroundColor(.gray)
                    } else {
                        ScrollView {
                            List(browser.entries, selection: Binding(
                                get: { browser.selection.count == 1 ? browser.selection.first : nil },
                                set: { id in browser.selection = id.map { [$0] } ?? [] }
                            )) { entry in
                                HStack(spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: { browser.selection.contains(entry.id) },
                                        set: { checked in
                                            if checked { browser.selection.insert(entry.id) }
                                            else { browser.selection.remove(entry.id) }
                                        }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .frame(width: 28.0)
                                    Text((entry.isDirectory ? "[Dir] " : "") + entry.name)
                                        .font(Font.body.emphasized(entry.isDirectory))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(entry.isDirectory ? "—" : Format.bytes(entry.size))
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .frame(width: 84.0, alignment: .trailing)
                                    Text(entry.mode ?? "")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.gray)
                                        .frame(width: 100.0, alignment: .leading)
                                    Text(entry.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .frame(width: 140.0, alignment: .leading)
                                }
                            }
                            .mirageDoubleClick {
                                if browser.selectedEntries.count == 1, let e = browser.selectedEntries.first {
                                    Task { await browser.open(e) }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                statusBar
            }
        }
        .task(id: "\(device.id)\(session.state.isActive)\(shellReady(session))") {
            browser.openFile = { url in openURL(url) }
            await browser.reloadSources()
        }
        .alert(deleteTitle, isPresented: $confirmDelete) {
            Button("Delete") {
                let items = browser.selectedEntries
                Task { await browser.delete(items) }
            }
            Button("Cancel") {}
        }
    }

    private var toolbar: some View {
        let selected = browser.selectedEntries
        let first = selected.first
        let idle = browser.busy == nil
        return HStack(spacing: 6) {
            Button("Back") { Task { await browser.goBack() } }.disabled(!browser.canGoBack || !idle)
            Button("Up") { Task { await browser.goUp() } }.disabled(browser.path == "/" || !idle)
            Button("Refresh") { Task { await browser.refresh() } }.disabled(browser.source == nil || !idle)
            Divider().frame(height: 16.0)
            Button("Open") { if let e = first { Task { await browser.open(e) } } }
                .disabled(selected.count != 1 || !idle)
            Button(selected.count > 1 ? "Save \(selected.count)…" : "Save…") { saveItems(selected) }
                .disabled(selected.isEmpty || !idle)
            if selected.count == 1, let e = first, !e.isDirectory, e.name.hasSuffix(".bin") {
                Button("Browse romfs") { Task { await browser.browseImage(e) } }
                    .winUIAccentButton()
                    .disabled(!idle)
            }
            Spacer()
            if browser.canWrite {
                Button("New Folder") { name = "untitled folder"; naming = .newFolder }.disabled(!idle)
                Button("Copy File…") { upload(directory: false) }
                    .winUIAccentButton()
                    .disabled(!idle)
                Button("Copy Folder…") { upload(directory: true) }.disabled(!idle)
                Button("Rename") { if let e = first { name = e.name; naming = .rename(e) } }
                    .disabled(selected.count != 1 || !idle)
                Button(selected.count > 1 ? "Delete (\(selected.count))" : "Delete") { confirmDelete = true }
                    .disabled(selected.isEmpty || !idle)
            }
            if browser.replaceableVolume != nil {
                Button("Replace Image…") { replaceImage() }
                    .winUIAccentButton()
                    .disabled(!idle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var statusBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(browser.crumbs.enumerated()), id: \.offset) { idx, crumb in
                if idx > 0 {
                    Text("/").foregroundColor(.gray)
                }
                let label = crumb.name == "/" ? (browser.source.map(rootName) ?? "/") : crumb.name
                Button(label) {
                    Task { await browser.go(to: crumb.path) }
                }
                .disabled(idx == browser.crumbs.count - 1)
            }
            Spacer()
            if let busy = browser.busy {
                Footnote(busy.title)
                if let p = busy.progress {
                    ProgressView(value: p).frame(width: 110.0)
                } else {
                    ProgressView()
                }
            } else {
                let selCount = browser.selection.count
                Footnote(selCount > 0
                         ? "\(selCount) of \(browser.entries.count) selected"
                         : "\(browser.entries.count) item\(browser.entries.count == 1 ? "" : "s")")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var sources: [SourceItem] {
        var out: [SourceItem] = []
        if browser.live {
            out.append(SourceItem(title: "Device", detail: "Live, through the shell", source: .live))
        }
        for v in browser.volumes {
            out.append(SourceItem(title: v.title, detail: "\(v.name) · \(v.format.rawValue) · \(Format.bytes(v.size))\(v.writable ? "" : " · read-only")",
                                  source: .volume(v)))
        }
        for name in browser.imageNames {
            out.append(SourceItem(title: name, detail: "romfs image", source: .image(name)))
        }
        return out
    }

    private func rootName(_ s: FileBrowser.Source) -> String {
        switch s {
        case .live: return device.name
        case .volume(let v): return v.title
        case .image(let name): return name
        }
    }

    private var modeText: String {
        if browser.live {
            return "Live through the device's shell: changes take effect immediately; large uploads are slow."
        }
        if case .image = browser.source { return "Read-only romfs image." }
        if browser.replaceableVolume != nil { return "Read-only romfs partition; Replace Image writes another romfs image over it." }
        return "The device is shut down: changes go into its storage image and show on the next boot."
    }

    private var deleteTitle: String {
        let items = browser.selectedEntries
        let base = items.count == 1 ? "Delete “\(items[0].name)”?" : "Delete \(items.count) items?"
        return base + (browser.live ? "\n\nThis changes the running device immediately." : "\n\nThis changes the device's storage image.")
    }

    private func shellReady(_ s: DeviceSession) -> Bool {
        if case .ready = s.shell { return true }
        return false
    }

    private func commitName() {
        guard let naming, !name.isEmpty, !name.contains("/") else { return }
        let text = name
        self.naming = nil
        Task {
            switch naming {
            case .newFolder: await browser.createFolder(text)
            case .rename(let e): await browser.rename(e, to: text)
            }
        }
    }

    private func saveItems(_ items: [GuestEntry]) {
        guard !items.isEmpty else { return }
        Task {
            if items.count == 1, let single = items.first, !single.isDirectory {
                guard let url = await chooseSaveDestination(title: "Save “\(single.name)”", defaultFileName: single.name) else { return }
                await browser.save(single, as: url)
            } else {
                let label = items.count == 1 ? "“\(items[0].name)”" : "\(items.count) items"
                guard let folder = await chooseFile(
                    title: "Save \(label) Into",
                    defaultButtonLabel: "Save Here",
                    allowSelectingFiles: false,
                    allowSelectingDirectories: true
                ) else { return }
                await browser.download(items, to: folder)
            }
        }
    }

    private func upload(directory: Bool) {
        Task {
            guard let url = await chooseFile(
                title: "Copy to \(browser.path)",
                defaultButtonLabel: "Copy",
                allowSelectingFiles: !directory,
                allowSelectingDirectories: directory
            ) else { return }
            await browser.upload([url])
        }
    }

    private func replaceImage() {
        Task {
            guard let url = await chooseFile(
                title: "Replace \(browser.replaceableVolume?.title ?? "") With",
                defaultButtonLabel: "Replace"
            ) else { return }
            await browser.replaceImage(with: url)
        }
    }
}
