import Foundation
import Testing
@testable import MirageKit

private let handoffKey = "00112233445566778899aabbccddeeff"

@Test func astroboxURLContainsOnlyTheThreeOrderedParameters() throws {
    let link = try AstroBoxConnectLink(port: 61532, authKey: handoffKey.uppercased(), mac: "aa:bb:cc:dd:ee:ff")
    let parts = try #require(URLComponents(url: link.url, resolvingAgainstBaseURL: false))
    #expect(parts.scheme == "astrobox")
    #expect(parts.host == "mirage")
    #expect(parts.path == "/connect")
    #expect(parts.queryItems?.map(\.name) == ["address", "authkey", "mac"])
    #expect(parts.queryItems?.map(\.value) == ["127.0.0.1:61532", handoffKey, "AA:BB:CC:DD:EE:FF"])
    #expect(!link.debugDescription.contains(handoffKey))
}

@Test func astroboxURLRejectsInvalidParameters() {
    for port in [0, -1, 65536] {
        #expect(throws: (any Error).self) { try AstroBoxConnectLink(port: port, authKey: handoffKey, mac: "AA:BB:CC:DD:EE:FF") }
    }
    #expect(throws: (any Error).self) { try AstroBoxConnectLink(port: 5566, authKey: "wrong", mac: "AA:BB:CC:DD:EE:FF") }
    #expect(throws: (any Error).self) { try AstroBoxConnectLink(port: 5566, authKey: handoffKey, mac: "AA:BB:CC:DD:EE") }
}

@Test func astroboxHandoffUsesWrittenCredentialsAndTheLaunchedMAC() throws {
    var device = VirtualDevice(name: "Test", profileID: "test", firmwareID: "test",
        identity: .init(did: "123", serial: "test", bluetoothAddress: "11:22:33:44:55:66"),
        binding: .generate())
    device.storage.factoryProperties = [.init(key: "persist.miwear_token_key", value: handoffKey)]
    let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    let link = try AstroBoxConnectLink.running(device: device, port: 5568,
        commandLine: "qemu -global driver=bes.btss,property=bdaddr,value=AA:BB:CC:DD:EE:FF", credentials: missing)
    #expect(link.mac == "AA:BB:CC:DD:EE:FF")
    let query = URLComponents(url: link.url, resolvingAgainstBaseURL: false)?.queryItems
    #expect(query?.first { $0.name == "authkey" }?.value == handoffKey)
    #expect(throws: (any Error).self) {
        try AstroBoxConnectLink.running(device: device, port: 5568, commandLine: "qemu", credentials: missing)
    }
}

@Test func linkKeysSyncPreservesOtherDevicesAndRespectsTimestamps() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mirage-lk-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let mirageKeys = dir.appendingPathComponent("link-keys")
    let externalKeys = dir.appendingPathComponent("emu-link-keys")

    let otherMAC = "2A:11:F5:42:13:81"
    let otherKey = "f99904455d4cf53dc08f8a4681e3ab5a"
    let bandMAC = "CA:77:2C:6E:2C:1D"
    let oldKey = "801821462ffa841d78763b6572b93d85"
    let newKey = "578f9e193710a46e4eaaf0dccc893129"
    let newestKey = "11223344556677889900aabbccddeeff"

    try "\(otherMAC)=\(otherKey)\n\(bandMAC)=\(oldKey)\n".write(to: externalKeys, atomically: true, encoding: .utf8)
    try "\(bandMAC)=\(newKey)\n".write(to: mirageKeys, atomically: true, encoding: .utf8)

    // Make Mirage's file newer than external's.
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = Date(timeIntervalSince1970: 1_700_000_100)
    try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: externalKeys.path)
    try FileManager.default.setAttributes([.modificationDate: t1], ofItemAtPath: mirageKeys.path)

    // Handoff pushes Mirage's newer key while preserving unrelated entries.
    #expect(AstroBoxLinkKeys.syncForExternalHandoff(mac: bandMAC, mirageLinkKeys: mirageKeys, externalLinkKeys: externalKeys))
    let extMap = AstroBoxLinkKeys.read(from: externalKeys)
    #expect(extMap[otherMAC] == otherKey)
    #expect(extMap[bandMAC] == newKey)

    // Now simulate external AstroBox re-pairing later (newer mtime).
    #expect(try AstroBoxLinkKeys.writeKey(newestKey, for: bandMAC, to: externalKeys))
    let t2 = Date(timeIntervalSince1970: 1_700_000_200)
    try FileManager.default.setAttributes([.modificationDate: t2], ofItemAtPath: externalKeys.path)

    // Built-in connect pulls external's newer key back to Mirage.
    #expect(AstroBoxLinkKeys.pullFromExternalIfNewer(mac: bandMAC, mirageLinkKeys: mirageKeys, externalLinkKeys: externalKeys))
    #expect(AstroBoxLinkKeys.read(from: mirageKeys)[bandMAC] == newestKey)
}
