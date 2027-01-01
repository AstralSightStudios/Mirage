import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The on-disk library: firmware packages, devices and custom profiles.
///
///     <root>/Firmwares/<package>/          unpacked OTA package + firmware.json
///     <root>/Devices/<uuid>/device.json    device record
///     <root>/Devices/<uuid>/*.img          its storage images
///     <root>/Devices/<uuid>/Logs/          console, UART and QEMU logs
///     <root>/Profiles/<id>.json            user device profiles
///     <root>/Downloads/                    partial archive downloads
public final class MirageLibrary: @unchecked Sendable {
    public let root: URL
    private let lock = NSLock()

    public static let defaultsSuite = "moe.astralsight.mirage"
    public static let libraryPathKey = "LibraryPath"

    public static var defaults: UserDefaults {
        if Bundle.main.bundleIdentifier == defaultsSuite {
            return .standard
        }
        return UserDefaults(suiteName: defaultsSuite) ?? .standard
    }

    /// Persists a preference value in the shared Mirage suite.
    /// On Windows/Linux (`swift-corelibs-foundation`), `UserDefaults` does not
    /// flush to disk until `synchronize()` is called.
    public static func setPreference(_ value: Any?, forKey key: String) {
        let d = defaults
        if let value {
            d.set(value, forKey: key)
        } else {
            d.removeObject(forKey: key)
        }
        d.synchronize()
    }

    public init(root: URL) throws {
        self.root = root
        for dir in [firmwaresDirectory, devicesDirectory, profilesDirectory, downloadsDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// The library the app and miragectl share (UserDefaults suite
    /// `moe.astralsight.mirage`, key `LibraryPath`).
    public static func shared() throws -> MirageLibrary {
        try MirageLibrary(root: configuredRoot)
    }

    public static var defaultRoot: URL {
        #if os(Windows)
        if let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local, isDirectory: true).appendingPathComponent("Mirage", isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mirage", isDirectory: true)
    }

    public static var configuredRoot: URL {
        if let env = ProcessInfo.processInfo.environment["MIRAGE_LIBRARY"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let path = defaults.string(forKey: libraryPathKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return defaultRoot
    }

    public static func setConfiguredRoot(_ url: URL?) {
        setPreference(url?.path, forKey: libraryPathKey)
    }

    public var firmwaresDirectory: URL { root.appendingPathComponent("Firmwares", isDirectory: true) }
    public var devicesDirectory: URL { root.appendingPathComponent("Devices", isDirectory: true) }
    public var profilesDirectory: URL { root.appendingPathComponent("Profiles", isDirectory: true) }
    public var downloadsDirectory: URL { root.appendingPathComponent("Downloads", isDirectory: true) }
    public var archiveCacheURL: URL { root.appendingPathComponent("archive-cache.json") }

    /// Rejects standalone image operations that name any path inside this
    /// library's managed Devices tree, including symlink-resolved aliases.
    public func isManagedDevicePath(_ url: URL) throws -> Bool {
        let devices = try canonicalFilePath(for: devicesDirectory)
        let lexical = url.standardizedFileURL.path
        let resolved = try canonicalFilePath(for: url)
        return Self.isWithin(lexical, root: devices) || Self.isWithin(resolved, root: devices)
    }

    /// Prevents user-selected host exports from writing into managed device
    /// storage while allowing destinations elsewhere on the host.
    public func validateHostOutputDestination(_ url: URL) throws {
        guard try !isManagedDevicePath(url) else {
            throw MirageError.invalid("Cannot export files into Mirage's managed Devices directory")
        }
    }

    func canonicalFilePath(for url: URL) throws -> String {
        guard url.isFileURL, isAbsoluteHostPath(url.path) else {
            throw MirageError.invalid("Image paths must be absolute file URLs")
        }
        let standardized = url.standardizedFileURL
        #if canImport(Darwin) || canImport(Glibc)
        var candidate = standardized.path
        var suffix: [String] = []
        while true {
            if let resolved = candidate.withCString({ realpath($0, nil) }) {
                let canonical = String(cString: resolved)
                free(resolved)
                return suffix.reduce(canonical) { parent, component in
                    parent == "/" ? "/" + component : parent + "/" + component
                }
            }
            guard errno == ENOENT else {
                throw MirageError.io("Cannot canonicalize image path: \(String(cString: strerror(errno)))")
            }
            let component = URL(fileURLWithPath: candidate).lastPathComponent
            guard !component.isEmpty, component != "/", candidate != "/" else {
                throw MirageError.io("Cannot canonicalize image path")
            }
            suffix.insert(component, at: 0)
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        #else
        return standardized.resolvingSymlinksInPath().path
        #endif
    }

    private static func isWithin(_ path: String, root: String) -> Bool {
        #if os(Windows)
        let lhs = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        let rhs = root.replacingOccurrences(of: "\\", with: "/").lowercased()
        return lhs == rhs || lhs.hasPrefix(rhs.hasSuffix("/") ? rhs : rhs + "/")
        #else
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        #endif
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: Profiles

    public func profiles() -> [DeviceProfile] {
        var all = DeviceProfile.builtins
        let files = (try? FileManager.default.contentsOfDirectory(at: profilesDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  var p = try? Self.decoder.decode(DeviceProfile.self, from: data) else { continue }
            p.builtin = false
            if let i = all.firstIndex(where: { $0.id == p.id }) {
                all[i] = p
            } else {
                all.append(p)
            }
        }
        return all
    }

    public func profile(_ id: String) -> DeviceProfile? {
        profiles().first { $0.id == id }
    }

    public func saveProfile(_ profile: DeviceProfile) throws {
        let launchLock = try ProfileLaunchLock.acquire(library: self, profileID: profile.id)
        defer { launchLock.release() }
        try saveProfile(profile, whileHolding: launchLock)
    }

    public func saveProfile(_ profile: DeviceProfile, whileHolding launchLock: ProfileLaunchLock) throws {
        try launchLock.assertHeld(library: self, profileID: profile.id)
        guard !profile.id.isEmpty, profile.id.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else {
            throw MirageError.invalid("Profile IDs may only contain letters, digits, '-', '_' and '.'")
        }
        var p = profile
        p.builtin = false
        let data = try Self.encoder.encode(p)
        try Self.writeAtomically(data, to: profilesDirectory.appendingPathComponent("\(p.id).json"))
    }

    public func deleteProfile(_ id: String) throws {
        let launchLock = try ProfileLaunchLock.acquire(library: self, profileID: id)
        defer { launchLock.release() }
        try deleteProfile(id, whileHolding: launchLock)
    }

    public func deleteProfile(_ id: String, whileHolding launchLock: ProfileLaunchLock) throws {
        try launchLock.assertHeld(library: self, profileID: id)
        let url = profilesDirectory.appendingPathComponent("\(id).json")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Firmware

    public func firmwareDirectory(_ id: String) -> URL {
        firmwaresDirectory.appendingPathComponent(id, isDirectory: true)
    }

    public func firmwares() -> [Firmware] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: firmwaresDirectory, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("firmware.json")) else { return nil }
            return try? Self.decoder.decode(Firmware.self, from: data)
        }.sorted { ($0.product, $1.version) < ($1.product, $0.version) }
    }

    public func firmware(_ id: String) -> Firmware? {
        guard let data = try? Data(contentsOf: firmwareDirectory(id).appendingPathComponent("firmware.json")) else { return nil }
        return try? Self.decoder.decode(Firmware.self, from: data)
    }

    func saveFirmware(_ fw: Firmware) throws {
        let data = try Self.encoder.encode(fw)
        try Self.writeAtomically(data, to: firmwareDirectory(fw.id).appendingPathComponent("firmware.json"))
    }

    public func deleteFirmware(_ id: String) throws {
        if let user = devices().first(where: { $0.firmwareID == id }) {
            throw MirageError.invalid("“\(user.name)” runs this firmware; delete or move that device first")
        }
        try FileManager.default.removeItem(at: firmwareDirectory(id))
    }

    // MARK: Devices

    public func deviceDirectory(_ id: UUID) -> URL {
        devicesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func devices() -> [VirtualDevice] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: devicesDirectory, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("device.json")) else { return nil }
            return try? Self.decoder.decode(VirtualDevice.self, from: data)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    public func device(_ id: UUID) -> VirtualDevice? {
        guard let data = try? Data(contentsOf: deviceDirectory(id).appendingPathComponent("device.json")) else { return nil }
        return try? Self.decoder.decode(VirtualDevice.self, from: data)
    }

    /// Finds a device by UUID, UUID prefix or (case-insensitive) name.
    public func findDevice(_ query: String) -> VirtualDevice? {
        let all = devices()
        if let u = UUID(uuidString: query), let d = all.first(where: { $0.id == u }) { return d }
        let q = query.lowercased()
        if let d = all.first(where: { $0.name.lowercased() == q }) { return d }
        let byPrefix = all.filter { $0.id.uuidString.lowercased().hasPrefix(q) }
        return byPrefix.count == 1 ? byPrefix[0] : nil
    }

    public func saveDevice(_ device: VirtualDevice, whileHolding launchLock: DeviceLaunchLock) throws {
        try launchLock.assertHeld(library: self, deviceID: device.id)
        lock.lock()
        defer { lock.unlock() }
        let dir = deviceDirectory(device.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(device)
        try Self.writeAtomically(data, to: dir.appendingPathComponent("device.json"))
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        #if os(Windows)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.lowercased())")
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: tmp) } }
        try data.write(to: tmp)
        try MirageFileIO.replaceFile(tmp, destination: url, allowOverwrite: true)
        published = true
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    public func deleteDevice(_ id: UUID, whileHolding launchLock: DeviceLaunchLock) throws {
        try launchLock.assertHeld(library: self, deviceID: id)
        guard let device = device(id) else { throw MirageError.notFound("Device not found") }
        try RuntimeOwnerGate.requireInactive(library: self, device: device,
                                             whileHolding: launchLock)
        try FileManager.default.removeItem(at: deviceDirectory(id))
    }

    public func paths(for device: VirtualDevice) -> DevicePaths {
        DevicePaths(root: deviceDirectory(device.id), shortID: device.shortID)
    }
}

/// Files of one device.
public struct DevicePaths: Sendable {
    public let root: URL
    public let shortID: String

    public var nor: URL { root.appendingPathComponent("nor.img") }
    public var sensorNOR: URL { root.appendingPathComponent("sensor-nor.img") }
    public var nand: URL { root.appendingPathComponent("nand.img") }
    public var emmc: URL { root.appendingPathComponent("emmc.img") }
    public var logs: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    public var screenshots: URL { root.appendingPathComponent("Screenshots", isDirectory: true) }
    public var astrobox: URL { root.appendingPathComponent("AstroBox", isDirectory: true) }
    public var pidFile: URL { root.appendingPathComponent("qemu.pid") }
    public var runtimeFile: URL { root.appendingPathComponent("runtime.json") }
    /// Stable sibling lock file; unlike sockets, it never lives under TMPDIR.
    public var launchLock: URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent).launch.lock")
    }

    /// Sockets live in a short per-device directory: unix socket paths are
    /// limited to 104 bytes and the library may be deep.
    public var runtime: URL {
        let external = ProcessInfo.processInfo.environment["MIRAGE_Q64GL_LOCAL_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let base: URL
        if let external,
           root.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path ==
             external.appendingPathComponent("Library").standardizedFileURL.path {
            base = external.appendingPathComponent("tmp", isDirectory: true)
        } else {
            base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        }
        return base
            .appendingPathComponent("mirage-\(shortID)", isDirectory: true)
    }

    public var qmpSocket: URL { runtime.appendingPathComponent("qmp.sock") }
    public var vncSocket: URL { runtime.appendingPathComponent("vnc.sock") }
    public var consoleSocket: URL { runtime.appendingPathComponent("console.sock") }
    public var gdbSocket: URL { runtime.appendingPathComponent("gdb.sock") }

    public func uartLog(_ n: Int) -> URL { logs.appendingPathComponent("uart\(n).log") }
    public var consoleLog: URL { logs.appendingPathComponent("console.log") }
    public var qemuLog: URL { logs.appendingPathComponent("qemu.log") }
    public var stdoutLog: URL { logs.appendingPathComponent("stdout.log") }
}

struct DeviceProfileLockContext {
    let device: VirtualDevice
    let profile: DeviceProfile
    let deviceLock: DeviceLaunchLock
    let profileLock: ProfileLaunchLock

    func release() {
        profileLock.release()
        deviceLock.release()
    }
}

extension MirageLibrary {
    func lockDeviceAndProfile(_ deviceID: UUID) throws -> DeviceProfileLockContext {
        let paths = DevicePaths(root: deviceDirectory(deviceID),
                               shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let deviceLock = try DeviceLaunchLock.acquire(for: paths)
        do {
            guard let device = device(deviceID) else { throw MirageError.notFound("Device not found") }
            let profileLock = try ProfileLaunchLock.acquire(library: self, profileID: device.profileID)
            do {
                guard let profile = profile(device.profileID) else {
                    throw MirageError.notFound("Device profile \(device.profileID) does not exist")
                }
                return DeviceProfileLockContext(device: device, profile: profile,
                                                deviceLock: deviceLock, profileLock: profileLock)
            } catch {
                profileLock.release()
                throw error
            }
        } catch {
            deviceLock.release()
            throw error
        }
    }
}

func isAbsoluteHostPath(_ path: String) -> Bool {
    guard !path.isEmpty, !path.utf8.contains(0) else { return false }
    #if os(Windows)
    if path.hasPrefix("/") || path.hasPrefix("\\") { return true }
    let chars = Array(path)
    return chars.count >= 3 && chars[0].isASCII && chars[0].isLetter &&
        chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\")
    #else
    return path.hasPrefix("/")
    #endif
}

#if os(Windows)
func windowsFilePath(_ url: URL) -> String {
    url.withUnsafeFileSystemRepresentation { ptr in
        if let ptr { return String(cString: ptr) }
        return url.path
    }
}
#endif
