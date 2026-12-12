import Foundation
import Testing
@testable import MirageKit

@Test(arguments: [false, true]) func archivedFirmwareImport(indexed: Bool) async throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("mirage-ota-\(UUID().uuidString)")
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let files: [(String, Data)] = [
        ("vela_ap.bin", Data("CHIP=best1503\nro.build.version=3.1.190\nmiwear.watch.n67cn\0".utf8)),
        ("system/fonts/shared.bin", Data("font".utf8)),
        ("system/images/shared.bin", Data("image".utf8)),
    ]
    let paths = files.map { ($0.0 == "vela_ap.bin" ? "/data/ota/app/" : "/") + $0.0 }
    let package = indexed ? otaFixture(files, paths: paths) : zipFixture(files)
    let source = tmp.appendingPathComponent("miwear.watch.n67cn_v3.1.190_full_test.bin")
    try package.write(to: source)
    let library = try MirageLibrary(root: tmp.appendingPathComponent("Library"))
    let fw = try await FirmwareImporter(library: library).importPackage(at: source)
    #expect(fw.product == "miwear.watch.n67cn")
    #expect(fw.version == "3.1.190")
    for (path, content) in files {
        #expect(try Data(contentsOf: library.firmwareDirectory(fw.id).appendingPathComponent(path)) == content)
    }
}

@Test(arguments: ["truncated", "offset", "path", "filename"])
func invalidIndexedFirmware(kind: String) throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("mirage-ota-\(UUID().uuidString)")
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    var data = otaFixture([("vela_ap.bin", Data("test".utf8))], paths: ["/data/ota/app/vela_ap.bin"])
    switch kind {
    case "truncated": data = Data(data.prefix(90))
    case "offset": data.replaceSubrange(176..<180, with: ImageBuilder.le32(UInt32.max))
    case "path": data = otaFixture([("vela_ap.bin", Data())], paths: ["/system/../vela_ap.bin"])
    default: data = otaFixture([("other.bin", Data())], paths: ["/data/ota/app/vela_ap.bin"])
    }
    let source = tmp.appendingPathComponent("firmware.bin")
    try data.write(to: source)
    #expect(throws: MirageError.self) {
        try IndexedOTA.prepare(source, as: tmp.appendingPathComponent("package.zip"))
    }
}

private func otaFixture(_ files: [(String, Data)], paths: [String]) -> Data {
    var header = Data(count: 92), payload = Data(count: 80)
    header.replaceSubrange(0..<4, with: ImageBuilder.le32(0x7E5A_5A60))
    payload.replaceSubrange(0..<4, with: ImageBuilder.le32(0x7E5A_5A5A))
    var offset = 80 + files.count * 128 + 4
    var contents = Data()
    for (i, file) in files.enumerated() {
        let zip = zipFixture([(URL(fileURLWithPath: file.0).lastPathComponent, file.1)])
        var record = Data(count: 128)
        record.replaceSubrange(4..<8, with: ImageBuilder.le32(UInt32(offset)))
        record.replaceSubrange(8..<12, with: ImageBuilder.le32(UInt32(zip.count)))
        let path = Data(paths[i].utf8)
        record.replaceSubrange(12..<(12 + path.count), with: path)
        payload.append(record)
        contents.append(zip)
        contents.append(Data(count: 4))
        offset += zip.count + 4
    }
    payload.append(Data(count: 4))
    payload.append(contents)
    header.replaceSubrange(84..<88, with: ImageBuilder.le32(UInt32(header.count)))
    header.replaceSubrange(88..<92, with: ImageBuilder.le32(UInt32(payload.count)))
    header.append(payload)
    return header
}

private func zipFixture(_ files: [(String, Data)]) -> Data {
    var output = Data(), directory = Data()
    for (name, content) in files {
        let filename = Data(name.utf8), size = UInt32(content.count)
        var local = Data(count: 30), central = Data(count: 46)
        local.replaceSubrange(0..<4, with: ImageBuilder.le32(0x0403_4B50))
        local[4] = 20
        local.replaceSubrange(14..<18, with: ImageBuilder.le32(ImageBuilder.crc32(content)))
        local.replaceSubrange(18..<22, with: ImageBuilder.le32(size))
        local.replaceSubrange(22..<26, with: ImageBuilder.le32(size))
        local[26] = UInt8(filename.count)
        central.replaceSubrange(0..<4, with: ImageBuilder.le32(0x0201_4B50))
        central[4] = 20
        central.replaceSubrange(6..<28, with: local[4..<26])
        central[28] = UInt8(filename.count)
        central.replaceSubrange(42..<46, with: ImageBuilder.le32(UInt32(output.count)))
        directory.append(central)
        directory.append(filename)
        output.append(local)
        output.append(filename)
        output.append(content)
    }
    var end = Data(count: 22)
    end.replaceSubrange(0..<4, with: ImageBuilder.le32(0x0605_4B50))
    end[8] = UInt8(files.count)
    end[10] = UInt8(files.count)
    end.replaceSubrange(12..<16, with: ImageBuilder.le32(UInt32(directory.count)))
    end.replaceSubrange(16..<20, with: ImageBuilder.le32(UInt32(output.count)))
    output.append(directory)
    output.append(end)
    return output
}
