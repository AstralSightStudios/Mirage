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
