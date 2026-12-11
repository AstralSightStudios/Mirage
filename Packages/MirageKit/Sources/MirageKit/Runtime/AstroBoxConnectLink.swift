import Foundation
#if os(macOS)
import AppKit
#elseif os(Windows)
import WinSDK
#endif

public struct AstroBoxConnectLink: Sendable, CustomDebugStringConvertible {
    public let address: String
    public let mac: String
    private let authKey: String

    public var debugDescription: String { "AstroBoxConnectLink(address: \(address), mac: \(mac), authKey: [redacted])" }

    public init(port: Int, authKey: String, mac: String) throws {
        guard (1...65535).contains(port) else { throw MirageError.invalid("Bluetooth bridge port is unavailable") }
        guard authKey.utf8.count == 32, authKey.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { throw MirageError.invalid("AuthKey must contain 32 hexadecimal characters") }
        guard mac.utf8.count == 17, FactoryIdentity.isValidAddress(mac) else {
            throw MirageError.invalid("Invalid Bluetooth MAC address")
        }
        self.address = "127.0.0.1:\(port)"
        self.authKey = authKey.lowercased()
        self.mac = mac.uppercased()
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = "astrobox"
        parts.host = "mirage"
        parts.path = "/connect"
        parts.queryItems = [
            URLQueryItem(name: "address", value: address),
            URLQueryItem(name: "authkey", value: authKey),
            URLQueryItem(name: "mac", value: mac),
        ]
        return parts.url!
    }

    static func running(device: VirtualDevice, port: Int, commandLine: String,
                        credentials: URL) throws -> AstroBoxConnectLink {
        let marker = "driver=bes.btss,property=bdaddr,value="
        guard let range = commandLine.range(of: marker) else {
            throw MirageError.invalid("Cannot determine this boot's Bluetooth address; restart the emulator")
        }
        let mac = String(commandLine[range.upperBound...].prefix(17)).uppercased()
        let factoryKey = device.storage.factoryProperties.first { $0.key == "persist.miwear_token_key" }?.value
        var key = factoryKey ?? (device.storage.factoryProperties.isEmpty && device.binding.bound ? device.binding.authKey : "")
        if let data = try? Data(contentsOf: credentials),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (saved["addr"] as? String)?.uppercased() == mac,
           let savedKey = saved["authkey"] as? String, BindInfo.isValidKey(savedKey) {
            key = savedKey
        }
        guard !key.isEmpty else { throw MirageError.invalid("The running device has no bound AuthKey") }
        return try AstroBoxConnectLink(port: port, authKey: key, mac: mac)
    }

    @MainActor
    public static func checkHandler(for url: URL) throws {
        #if os(macOS)
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
            throw MirageError.notFound("AstroBox is not installed or its URL scheme is not registered")
        }
        #endif
    }

    @MainActor
    public static func open(_ url: URL) async throws {
        #if os(macOS)
        guard NSWorkspace.shared.open(url) else {
            throw MirageError.process("Could not open AstroBox")
        }
        #elseif os(Windows)
        let verb = Array("open".utf16) + [0]
        let target = Array(url.absoluteString.utf16) + [0]
        let result = verb.withUnsafeBufferPointer { verb in
            target.withUnsafeBufferPointer { target in
                ShellExecuteW(nil, verb.baseAddress, target.baseAddress, nil, nil, SW_SHOWNORMAL)
            }
        }
        guard let result, Int(bitPattern: result) > 32 else {
            throw MirageError.process("Could not open AstroBox; install it and register its URL scheme")
        }
        #else
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
            process.arguments = [url.absoluteString]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                if process.terminationStatus == 0 { continuation.resume() }
                else { continuation.resume(throwing: MirageError.process("Could not open AstroBox; check its URL scheme registration")) }
            }
            do { try process.run() }
            catch { continuation.resume(throwing: MirageError.process("Could not launch the system URL handler")) }
        }
        #endif
    }
}
