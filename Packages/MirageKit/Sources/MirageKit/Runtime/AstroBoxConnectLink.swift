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
        #elseif os(Windows)
        guard let scheme = url.scheme, !scheme.isEmpty else {
            throw MirageError.invalid("Missing AstroBox URL scheme")
        }
        let subkey = Array(scheme.utf16) + [0]
        var handle: HKEY?
        let status = subkey.withUnsafeBufferPointer { ptr in
            RegOpenKeyExW(HKEY_CLASSES_ROOT, ptr.baseAddress, 0, REGSAM(KEY_QUERY_VALUE), &handle)
        }
        if let handle { RegCloseKey(handle) }
        guard status == ERROR_SUCCESS else {
            throw MirageError.notFound("AstroBox is not installed or its URL scheme (\(scheme)://) is not registered")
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

/// Keeps Mirage's per-device `AstroBox/link-keys` and the external AstroBox
/// app's `emu-link-keys` in sync for the same virtual Bluetooth peer
/// (`C0:FF:EE:00:00:01`), preventing `status 0x05` link-key mismatch errors
/// when switching between built-in Companion Core and external AstroBox.
public enum AstroBoxLinkKeys {
    public static let astroboxAppIdentifier = "moe.astralsight.astrobox"

    /// Default path to the external AstroBox app's `emu-link-keys` file
    /// (matches Tauri v2 `app_data_dir()` on Windows, macOS, and Linux).
    public static func externalURL() -> URL? {
        #if os(Windows)
        if let appData = ProcessInfo.processInfo.environment["APPDATA"], !appData.isEmpty {
            return URL(fileURLWithPath: appData, isDirectory: true)
                .appendingPathComponent(astroboxAppIdentifier, isDirectory: true)
                .appendingPathComponent("emu-link-keys")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(astroboxAppIdentifier, isDirectory: true)
            .appendingPathComponent("emu-link-keys")
        #elseif os(macOS)
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(astroboxAppIdentifier, isDirectory: true)
            .appendingPathComponent("emu-link-keys")
        #else
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent(astroboxAppIdentifier, isDirectory: true)
                .appendingPathComponent("emu-link-keys")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share", isDirectory: true)
            .appendingPathComponent(astroboxAppIdentifier, isDirectory: true)
            .appendingPathComponent("emu-link-keys")
        #endif
    }

    /// Parses valid `MAC=32-hex-key` entries from a link-keys file.
    public static func read(from url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let mac = line[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            let key = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
            guard FactoryIdentity.isValidAddress(mac), BindInfo.isValidKey(key) else { continue }
            map[mac] = key
        }
        return map
    }

    /// Updates or appends `mac=key` while preserving all other entries in order.
    /// Does nothing if the file already stores the exact same key for `mac`.
    @discardableResult
    public static func writeKey(_ key: String, for mac: String, to url: URL, createDirectory: Bool = true) throws -> Bool {
        let normMac = mac.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard FactoryIdentity.isValidAddress(normMac), BindInfo.isValidKey(normKey) else { return false }

        var lines: [String] = []
        var foundIndex: Int?
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = String(raw)
                if let eq = line.firstIndex(of: "=") {
                    let existingMac = line[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
                    if existingMac == normMac {
                        let existingKey = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
                        if foundIndex == nil {
                            if existingKey == normKey {
                                return false
                            }
                            foundIndex = lines.count
                            lines.append("\(normMac)=\(normKey)")
                        }
                        continue
                    }
                }
                lines.append(line)
            }
        }
        if foundIndex == nil {
            lines.append("\(normMac)=\(normKey)")
        }

        let dir = url.deletingLastPathComponent()
        if createDirectory {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } else if !FileManager.default.fileExists(atPath: dir.path) {
            return false
        }
        let output = lines.joined(separator: "\n") + "\n"
        let payload = Data(output.utf8)
        do {
            try payload.write(to: url, options: .atomic)
        } catch {
            try payload.write(to: url)
        }
        return true
    }

    /// Pushes Mirage's stored key for `mac` into external AstroBox's `emu-link-keys`.
    /// When `onlyIfExternalDirectoryExists` is true, does nothing if AstroBox has
    /// never created its data directory on this machine.
    @discardableResult
    public static func pushToExternal(
        mac: String,
        mirageLinkKeys: URL,
        externalLinkKeys: URL? = externalURL(),
        onlyIfExternalDirectoryExists: Bool = true
    ) -> Bool {
        let normMac = mac.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let extURL = externalLinkKeys,
              let mirageKey = read(from: mirageLinkKeys)[normMac] else { return false }
        return (try? writeKey(mirageKey, for: normMac, to: extURL,
                              createDirectory: !onlyIfExternalDirectoryExists)) ?? false
    }

    /// Syncs the key for `mac` before handing off to external AstroBox:
    /// - If AstroBox has no key for `mac`, or Mirage's file is newer/same age,
    ///   pushes Mirage's key into external AstroBox's `emu-link-keys`.
    /// - If AstroBox already has a key for `mac` and its file is strictly newer
    ///   than Mirage's file, leaves AstroBox's key intact and pulls it back to Mirage.
    @discardableResult
    public static func syncForExternalHandoff(
        mac: String,
        mirageLinkKeys: URL,
        externalLinkKeys: URL? = externalURL()
    ) -> Bool {
        let normMac = mac.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let extURL = externalLinkKeys else { return false }
        let mirageKey = read(from: mirageLinkKeys)[normMac]
        let extKey = read(from: extURL)[normMac]
        if let mirageKey {
            if let extKey {
                if extKey == mirageKey { return false }
                let mirageDate = modificationDate(of: mirageLinkKeys) ?? .distantPast
                let extDate = modificationDate(of: extURL) ?? .distantPast
                if extDate > mirageDate {
                    return (try? writeKey(extKey, for: normMac, to: mirageLinkKeys, createDirectory: true)) ?? false
                }
            }
            return (try? writeKey(mirageKey, for: normMac, to: extURL, createDirectory: true)) ?? false
        }
        return false
    }

    /// Pulls external AstroBox's key for `mac` into Mirage's `link-keys` if Mirage
    /// has no key yet or external AstroBox's file was modified more recently.
    @discardableResult
    public static func pullFromExternalIfNewer(
        mac: String,
        mirageLinkKeys: URL,
        externalLinkKeys: URL? = externalURL()
    ) -> Bool {
        let normMac = mac.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let extURL = externalLinkKeys,
              let extKey = read(from: extURL)[normMac] else { return false }
        let mirageKey = read(from: mirageLinkKeys)[normMac]
        if mirageKey == extKey { return false }
        if mirageKey != nil {
            let mirageDate = modificationDate(of: mirageLinkKeys) ?? .distantPast
            let extDate = modificationDate(of: extURL) ?? .distantPast
            guard extDate > mirageDate else { return false }
        }
        return (try? writeKey(extKey, for: normMac, to: mirageLinkKeys, createDirectory: true)) ?? false
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }
}
