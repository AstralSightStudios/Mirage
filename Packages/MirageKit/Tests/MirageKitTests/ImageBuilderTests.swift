import Foundation
import Testing
@testable import MirageKit
#if canImport(Darwin)
import Darwin
#endif

private func minimalGPTImage() -> Data {
    var image = Data(count: 1024)
    image.replaceSubrange(512..<520, with: Data("EFI PART".utf8))
    var tableLBA = UInt64(2).littleEndian
    var entryCount = UInt32(0).littleEndian
    var entrySize = UInt32(128).littleEndian
    withUnsafeBytes(of: &tableLBA) { image.replaceSubrange(584..<592, with: $0) }
    withUnsafeBytes(of: &entryCount) { image.replaceSubrange(592..<596, with: $0) }
    withUnsafeBytes(of: &entrySize) { image.replaceSubrange(596..<600, with: $0) }
    return image
}

@Test func uuid5MatchesPython() {
    // python3 -c 'import uuid; print(uuid.uuid5(uuid.UUID("6f8a3c8e-1b70-4d2e-9a5e-0e3b7d1c1700"), "disk"))'
    let u = ImageBuilder.uuid5(ImageBuilder.namespace, "disk")
    #expect(u.uuidString.lowercased() == "ec6363be-2e8c-5e11-a4ad-d493cb9980d5")
}

@Test func crc32() {
    #expect(ImageBuilder.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
}

@Test func packageNames() {
    let p = ProductCatalog.parsePackageName("miwear.watch.q63_v4.101.020_full_4eabac72.bin")
    #expect(p?.product == "miwear.watch.q63")
    #expect(p?.version == "4.101.020")
    #expect(p?.kind == "full")
    let i = ProductCatalog.parsePackageName("miwear.watch.p67tc_v3.101.043_from_v3.100.170_incremental_42ee0350.bin")
    #expect(i?.kind == "from_v3.100.170_incremental")
}

@Test(arguments: ["q65", "q65gl"]) func officialDownloadImport(model: String) async throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("mirage-import-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tmp) }
    let source = tmp.appendingPathComponent("hash_upd_miwear.watch.\(model)")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    let ap = Data("CHIP=best1502p\nro.build.version=4.100.087\nmiwear.watch.q65\0miwear.watch.q65gl\0".utf8)
    try ap.write(to: source.appendingPathComponent("vela_ap.bin"))
    let library = try MirageLibrary(root: tmp.appendingPathComponent("Library"))
    let fw = try await FirmwareImporter(library: library).importPackage(at: source)
    #expect(fw.product == "miwear.watch.\(model)")
    #expect(fw.version == "4.100.087")
    #expect(fw.id == "miwear.watch.\(model)_v4.100.087_full_imported")
    #expect(try Data(contentsOf: library.firmwareDirectory(fw.id).appendingPathComponent("vela_ap.bin")) == ap)
}

@Test func nshOutput() {
    let text = "ps\r\n  PID GROUP\r\n    0     0 Idle\r\nap> \u{1B}[K"
    #expect(NSHOutput.isComplete(text, command: "ps"))
    #expect(NSHOutput.body(text, command: "ps") == "  PID GROUP\n    0     0 Idle")
}

@Test func factoryRoundTrip() throws {
    let part = DeviceProfile.p67.storage.factory
    let props: [FactoryIdentity.Property] = [.init(key: "ro.factory.did", value: "1"), .init(key: "a.b", value: "c")]
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-test-nor.img")
    try ImageBuilder.createErasedNOR(at: url, size: 0x100_0000)
    defer { try? FileManager.default.removeItem(at: url) }
    try ImageBuilder.writeFactory(into: url, part: part, properties: props)
    #expect(try ImageBuilder.readFactory(from: url, part: part) == props)
}

@Test func yaffs2DirectoryTree() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-yaffs-\(UUID().uuidString)")
    let sys = tmp.appendingPathComponent("system")
    let fontDir = sys.appendingPathComponent("font")
    try FileManager.default.createDirectory(at: fontDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let fileData = Data("sample-font-data-for-testing".utf8)
    try fileData.write(to: fontDir.appendingPathComponent("test.ttf"))

    let files = try Yaffs2.systemFiles(in: tmp)
    #expect(files.count == 2) // font dir + test.ttf file
    #expect(files.contains(where: { $0.isDirectory && $0.name == "font" }))
    #expect(files.contains(where: { !$0.isDirectory && $0.name == "test.ttf" }))

    let pages = try Yaffs2.pageCount(files)
    #expect(pages == 3) // 1 for font dir header, 1 for test.ttf header, 1 for test.ttf data chunk

    var emitted = 0
    try Yaffs2.forEachPage(files) { page in
        #expect(page.count == Yaffs2.chunkData + 16)
        emitted += 1
    }
    #expect(emitted == 3)
}

@Test func p65FactoryRoundTrip() throws {
    let part = DeviceProfile.p65.storage.factory
    let props: [FactoryIdentity.Property] = [
        .init(key: "ro.factory.did", value: "1502000001"),
        .init(key: "ro.factory.psn", value: "QEMU1502P00001"),
        .init(key: "ro.factory.mac_bt", value: "C0:FF:EE:15:02:01"),
        .init(key: "ro.factory.key", value: "0123456789ABCDEF"),
        .init(key: "ro.factory.fsn", value: "QEMU1502P00001"),
        .init(key: "ro.factory.sku", value: "M2509W1"),
    ]
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-test-p65-nor.img")
    try ImageBuilder.createErasedNOR(at: url, size: 0x100_0000)
    defer { try? FileManager.default.removeItem(at: url) }
    try ImageBuilder.writeFactory(into: url, part: part, properties: props)
    let readBack = try ImageBuilder.readFactory(from: url, part: part)
    #expect(readBack == props)
}

@Test func q65FactoryRoundTrip() throws {
    let part = DeviceProfile.q65.storage.factory
    let props: [FactoryIdentity.Property] = [
        .init(key: "ro.factory.did", value: "1502000002"),
        .init(key: "ro.factory.psn", value: "QEMU1502P00002"),
        .init(key: "ro.factory.mac_bt", value: "C0:FF:EE:15:02:02"),
        .init(key: "ro.factory.key", value: "0123456789ABCDEF"),
        .init(key: "ro.factory.fsn", value: "QEMU1502P00002"),
        .init(key: "ro.factory.sku", value: "M2611W1"),
    ]
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-test-q65-nor.img")
    try ImageBuilder.createErasedNOR(at: url, size: 0x100_0000)
    defer { try? FileManager.default.removeItem(at: url) }
    try ImageBuilder.writeFactory(into: url, part: part, properties: props)
    let readBack = try ImageBuilder.readFactory(from: url, part: part)
    #expect(readBack == props)
}

@Test func watchS5DataPartition() throws {
    let emmc = try #require(DeviceProfile.q63.storage.emmc)
    #expect(emmc.sizeGiB == 4)
    #expect(emmc.blank.first { $0.name == "data" }?.mib == 2048)
}

@Test func q65NANDGeometry() {
    guard let nand = DeviceProfile.q65.storage.nand else {
        #expect(Bool(false), "q65 profile missing nand spec")
        return
    }
    #expect(nand.resourceFirstPage == 0)
    #expect(nand.resourcePages == 120320)
    #expect(nand.dataFirstPage == 122880)
    #expect(nand.dataPageCount == 118784)
}

@Test func p65NSHInjectorPlan() throws {
    let fwURL = URL(fileURLWithPath: "/Volumes/EXT0/GitHub/qemu-miwear/miwear.watch.p65_v3.100.043_full_662aa7db/vela_ap.bin")
    guard FileManager.default.fileExists(atPath: fwURL.path) else { return }
    let plan = try NSHInjector.plan(firmware: fwURL)
    #expect(plan.shMain == 0x0c5ad859)
    #expect(plan.shName == 0x3c181fac)
    #expect(plan.call == 0x0c4c3002)
    #expect(plan.spawn == 0x0c4c96f4)
}

#if canImport(Darwin)
@Test func managedDevicePathIsRejectedByStandaloneGPTReader() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-standalone-gpt-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try MirageLibrary(root: root.appendingPathComponent("Library"))
    let managedDirectory = library.devicesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
    let managed = managedDirectory.appendingPathComponent("emmc.img")
    let bytes = Data("managed-image".utf8)
    try bytes.write(to: managed)

    let external = root.appendingPathComponent("external.img")
    try minimalGPTImage().write(to: external)
    #expect(try ImageBuilder.readStandaloneGPT(at: external, library: library).isEmpty)

    var directRejected = false
    do { _ = try ImageBuilder.readStandaloneGPT(at: managed, library: library) }
    catch { directRejected = true }
    #expect(directRejected)
    #expect(try Data(contentsOf: managed) == bytes)

    let alias = root.appendingPathComponent("managed-alias.img")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: managed)
    var symlinkRejected = false
    do { _ = try ImageBuilder.readStandaloneGPT(at: alias, library: library) }
    catch { symlinkRejected = true }
    #expect(symlinkRejected)
    #expect(try Data(contentsOf: managed) == bytes)
}

@Test func hostOutputDestinationGuardRejectsManagedPathsAndAllowsExternalExports() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-host-export-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try MirageLibrary(root: root.appendingPathComponent("Library"))
    let managedDirectory = library.devicesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
    let managedOutput = managedDirectory.appendingPathComponent("export.bin")
    let managedBytes = Data("protected managed image".utf8)
    try managedBytes.write(to: managedOutput)

    let externalOutput = root.appendingPathComponent("export.bin")
    try library.validateHostOutputDestination(externalOutput)

    var directRejected = false
    do { try library.validateHostOutputDestination(managedOutput) }
    catch { directRejected = true }
    #expect(directRejected)
    #expect(try Data(contentsOf: managedOutput) == managedBytes)

    let managedAlias = root.appendingPathComponent("managed-alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: managedAlias, withDestinationURL: library.devicesDirectory)
    var aliasRejected = false
    do { try library.validateHostOutputDestination(managedAlias.appendingPathComponent("new-export.bin")) }
    catch { aliasRejected = true }
    #expect(aliasRejected)
    #expect(!FileManager.default.fileExists(atPath: managedAlias.appendingPathComponent("new-export.bin").path))
    #expect(try Data(contentsOf: managedOutput) == managedBytes)
}

@Test func standaloneImageIORejectsManagedPathsBeforeIO() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-standalone-io-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try MirageLibrary(root: root.appendingPathComponent("Library"))
    let managedDirectory = library.devicesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
    let existingOutput = managedDirectory.appendingPathComponent("nor.img")
    let original = Data("do-not-overwrite".utf8)
    try original.write(to: existingOutput)
    let missingOutput = managedDirectory.appendingPathComponent("new-nor.img")

    var existingRejected = false
    do {
        try ImageBuilder.buildStandaloneNOR(at: existingOutput, size: 4096,
                                            part: DeviceProfile.p67.storage.factory,
                                            properties: [], library: library)
    } catch { existingRejected = true }
    #expect(existingRejected)
    #expect(try Data(contentsOf: existingOutput) == original)

    var missingRejected = false
    do {
        try ImageBuilder.buildStandaloneNOR(at: missingOutput, size: 4096,
                                            part: DeviceProfile.p67.storage.factory,
                                            properties: [], library: library)
    } catch { missingRejected = true }
    #expect(missingRejected)
    #expect(!FileManager.default.fileExists(atPath: missingOutput.path))

    let resource = managedDirectory.appendingPathComponent("resource.bin")
    try original.write(to: resource)
    let externalOutput = root.appendingPathComponent("nand.img")
    var managedInputRejected = false
    do {
        try ImageBuilder.buildStandaloneNAND(at: externalOutput, spec: DeviceProfile.q65.storage.nand!,
                                             resource: resource, systemDir: nil, library: library)
    } catch { managedInputRejected = true }
    #expect(managedInputRejected)
    #expect(!FileManager.default.fileExists(atPath: externalOutput.path))
    #expect(try Data(contentsOf: existingOutput) == original)
}

@Test func standaloneGPTUsesSameDescriptorAcrossPathReplacement() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirage-gpt-race-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try MirageLibrary(root: root.appendingPathComponent("Library"))
    let managedDirectory = library.devicesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
    let managed = managedDirectory.appendingPathComponent("emmc.img")
    let managedBytes = Data("protected-managed-image".utf8)
    try managedBytes.write(to: managed)
    let external = root.appendingPathComponent("external.img")
    try minimalGPTImage().write(to: external)

    var pathReplaced = false
    var refusedOrReadOriginal = false
    do {
        let result = try ImageBuilder.readStandaloneGPT(at: external, library: library) {
            try FileManager.default.removeItem(at: external)
            try FileManager.default.createSymbolicLink(at: external, withDestinationURL: managed)
            pathReplaced = true
        }
        refusedOrReadOriginal = result.isEmpty
    } catch {
        refusedOrReadOriginal = true
    }
    #expect(pathReplaced)
    #expect(refusedOrReadOriginal)
    #expect(try Data(contentsOf: managed) == managedBytes)
}
#endif
