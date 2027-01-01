import Foundation
import MirageKit
import SwiftCrossUI

/// Firmware library and the MiWear Firmware Archives on GitHub.
struct ArchiveWindow: View {
    var model: AppModel
    @State var selection: String? = ArchiveWindow.libraryID
    @State var search = ""
    @State var emulatableOnly = true
    @Environment(\.chooseFile) var chooseFile

    static let libraryID = "library:"

    var body: some View {
        let archive = model.archive
        let products = archive.products
            .filter { !emulatableOnly || archive.isEmulatable($0) }
            .filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) || ProductCatalog.name(of: $0).localizedCaseInsensitiveContains(search) }
            .sorted { (ProductCatalog.name(of: $0), $0) < (ProductCatalog.name(of: $1), $1) }
        let items = [ArchiveSidebarItem(id: Self.libraryID, title: "Installed Firmware (\(model.firmwares.count))", detail: "Library", product: nil, emulatable: false)]
            + products.map { ArchiveSidebarItem(id: $0, title: ProductCatalog.name(of: $0), detail: $0, product: $0, emulatable: archive.isEmulatable($0)) }

        NavigationSplitView {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search products", text: $search)
                ScrollView {
                    List(items, selection: $selection) { item in
                        HStack(spacing: 8) {
                            if let prod = item.product {
                                let profile = model.profiles.first { $0.runs(product: prod) }
                                DeviceGlyph(profile: profile, size: 24, active: item.emulatable)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title).lineLimit(1)
                                Footnote(item.detail)
                            }
                            Spacer()
                            if item.emulatable {
                                Text("✓").foregroundColor(.green)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                Toggle("Emulatable devices only", isOn: $emulatableOnly)
                    .toggleStyle(.checkbox)
                if let e = archive.error {
                    Text(e).font(.caption).foregroundColor(.orange).lineLimit(3)
                } else if let t = archive.fetchedAt {
                    Footnote("Updated \(Format.relative(t))")
                }
                Button(archive.loading ? "Refreshing…" : "Refresh") { archive.refresh() }
                    .disabled(archive.loading)
            }
            .padding(10)
            .frame(minWidth: 276)
        } detail: {
            if let product = selection, product != Self.libraryID {
                ProductDetail(model: model, product: product)
            } else {
                LibraryDetail(
                    model: model,
                    importFile: { importPackage(directory: false) },
                    importFolder: { importPackage(directory: true) }
                )
            }
        }
        .onAppear { archive.refreshIfStale() }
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

struct ArchiveSidebarItem: Identifiable {
    let id: String
    let title: String
    let detail: String
    let product: String?
    let emulatable: Bool
}

private struct ProductDetail: View {
    var model: AppModel
    let product: String

    var body: some View {
        let archive = model.archive
        let releases = archive.releases(of: product)
        let emulatable = archive.isEmulatable(product)
        let profile = model.profiles.first { $0.runs(product: product) }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    DeviceGlyph(profile: profile, size: 52, active: emulatable)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ProductCatalog.name(of: product)).font(.title2).emphasized()
                        Footnote(product)
                        if emulatable, let profile {
                            Text("Runs on the \(profile.name) profile (\(profile.chip))").foregroundColor(.green)
                        } else {
                            Footnote("No device profile emulates this product yet")
                        }
                    }
                }
                ForEach(releases) { r in
                    ReleaseRow(model: model, release: r, emulatable: emulatable)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ReleaseRow: View {
    var model: AppModel
    let release: ArchiveRelease
    let emulatable: Bool
    @State var showNotes = false
    @Environment(\.openURL) var openURL

    var body: some View {
        let archive = model.archive
        let asset = release.fullPackage
        InspectorSection {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("HyperOS \(release.version)").font(.headline)
                    Footnote("\(Format.date(release.publishedAt)) · \(asset.map { Format.bytes($0.size) } ?? "no full package") · \(release.assets.count) package\(release.assets.count == 1 ? "" : "s")")
                }
                Spacer()
                if let asset {
                    if let fw = archive.installed(asset) {
                        Text("In Library").foregroundColor(.green)
                        if emulatable {
                            Button("Create Device") { model.newDevice(with: fw) }
                                .winUIAccentButton()
                        }
                    } else if let t = archive.transfer(for: asset) {
                        VStack(alignment: .trailing, spacing: 2) {
                            ProgressView(value: t.progress).frame(width: 160.0)
                            Footnote(t.phase == .downloading ? t.detail : "Importing · \(t.detail)")
                        }
                        if t.phase == .downloading {
                            Button("Cancel") { archive.cancel(asset) }
                        }
                    } else {
                        Button("Download") { archive.download(release) }
                        if emulatable {
                            Button("Download & Create Device") { archive.download(release, then: true) }
                                .winUIAccentButton()
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button("View on GitHub") { openURL(release.url) }
                if !release.notes.isEmpty {
                    Button(showNotes ? "Hide Release Notes" : "Release Notes") { showNotes.toggle() }
                }
                if let asset, let sha = asset.sha256 {
                    Footnote("SHA-256 \(sha.prefix(16))…")
                }
            }
            if showNotes {
                Text(release.notes).font(.callout).foregroundColor(.gray).textSelectionEnabled()
            }
        }
    }
}

private struct LibraryDetail: View {
    var model: AppModel
    let importFile: () -> Void
    let importFolder: () -> Void
    @State var toDelete: Firmware?
    @Environment(\.revealFile) var revealFile

    var body: some View {
        let imports = model.archive.importsInProgress.map { ImportRow(path: $0.0, transfer: $0.1) }
        let pendingDelete = toDelete
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Installed Firmware").font(.headline)
                Spacer()
                Button("Import Package…") { importFile() }
                    .winUIAccentButton()
                Button("Import Folder…") { importFolder() }
            }
            .padding(12)
            Divider()
            if model.firmwares.isEmpty && imports.isEmpty {
                ContentUnavailableView {
                    Text("No Firmware")
                } description: {
                    Text("Import an official full OTA package (.zip / .bin), an unpacked folder, or download one from the archive on the left.")
                } actions: {
                    HStack(spacing: 8) {
                        Button("Import Package…") { importFile() }
                            .winUIAccentButton()
                        Button("Import Folder…") { importFolder() }
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.firmwares) { fw in
                            let profile = model.profiles.first { $0.runs(fw) }
                            HStack(spacing: 10) {
                                DeviceGlyph(profile: profile, size: 28, active: profile != nil)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(fw.marketingName) · HyperOS \(fw.version)").emphasized()
                                    Footnote("\(fw.product) · \(fw.chip ?? "?") · \(Format.bytes(fw.totalSize)) · \(model.devices.filter { $0.firmwareID == fw.id }.count) device(s) · \(fw.sourceTitle)")
                                }
                                Spacer()
                                if profile != nil {
                                    Button("Create Device") { model.newDevice(with: fw) }
                                        .winUIAccentButton()
                                }
                                Menu("…") {
                                    Button("Show Files") { revealFile?(model.library.firmwareDirectory(fw.id)) }
                                    Button("Remove from Library") { toDelete = fw }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            ForEach(imports) { row in
                HStack(spacing: 8) {
                    Text("Importing \(URL(fileURLWithPath: row.path).lastPathComponent)").lineLimit(1)
                    ProgressView(value: row.transfer.progress).frame(width: 200.0)
                    Footnote(row.transfer.detail)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .alert(Binding(get: { pendingDelete.map { "Remove \($0.marketingName) \($0.version)?\n\nThe unpacked images are deleted from the library." } },
                       set: { if $0 == nil { toDelete = nil } })) {
            Button("Remove") { if let fw = pendingDelete { model.deleteFirmware(fw.id) }; toDelete = nil }
            Button("Cancel") { toDelete = nil }
        }
    }
}
