import Foundation
import Testing
@testable import MirageKit

#if canImport(Darwin)
import Darwin

private enum FixtureProtocol {
    case qmp
    case vnc
    case console
}

private final class LocalEndpointServer: @unchecked Sendable {
    let endpoint: QEMUEndpoint
    private let kind: FixtureProtocol
    private var listener: Int32 = -1
    private let accepted = DispatchSemaphore(value: 0)
    private let completed = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var client: Int32 = -1

    init(kind: FixtureProtocol, useTCP: Bool, unixPath: String) throws {
        self.kind = kind
        if useTCP {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw FixtureSocketError("socket") }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 1) == 0 else {
                Darwin.close(fd)
                throw FixtureSocketError("bind/listen TCP")
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &length)
                }
            }
            guard named == 0 else {
                Darwin.close(fd)
                throw FixtureSocketError("getsockname TCP")
            }
            listener = fd
            endpoint = .tcp(Int(UInt16(bigEndian: actual.sin_port)))
        } else {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw FixtureSocketError("socket") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(unixPath.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
                Darwin.close(fd)
                throw FixtureSocketError("fixture Unix path too long")
            }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: bytes)
                buffer[bytes.count] = 0
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 1) == 0 else {
                Darwin.close(fd)
                throw FixtureSocketError("bind/listen Unix")
            }
            listener = fd
            endpoint = .unix(unixPath)
        }
    }

    func start() {
        _ = signal(SIGPIPE, SIG_IGN)
        lock.lock()
        let listeningSocket = listener
        lock.unlock()
        let thread = Thread { [self] in
            let acceptedClient = Darwin.accept(listeningSocket, nil, nil)
            guard acceptedClient >= 0 else { return }
            var on: Int32 = 1
            _ = setsockopt(acceptedClient, SOL_SOCKET, SO_NOSIGPIPE, &on,
                           socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            client = acceptedClient
            lock.unlock()
            accepted.signal()
            do {
                switch kind {
                case .qmp: try serveQMP(acceptedClient)
                case .vnc: try serveVNC(acceptedClient)
                case .console: break
                }
            } catch {
                // The test observes completion only after the full protocol exchange.
            }
        }
        thread.name = "LocalEndpointServer"
        thread.start()
    }

    func waitForAccept() -> Bool {
        accepted.wait(timeout: .now() + 10) == .success
    }

    func waitForProtocol() -> Bool {
        completed.wait(timeout: .now() + 10) == .success
    }

    func close() {
        lock.lock()
        let acceptedClient = client
        let listeningSocket = listener
        client = -1
        listener = -1
        lock.unlock()
        if acceptedClient >= 0 {
            _ = Darwin.shutdown(acceptedClient, SHUT_RDWR)
            Darwin.close(acceptedClient)
        }
        if listeningSocket >= 0 {
            _ = Darwin.shutdown(listeningSocket, SHUT_RDWR)
            Darwin.close(listeningSocket)
        }
    }

    deinit { close() }

    private func serveQMP(_ fd: Int32) throws {
        try write(Data("{\"QMP\":{\"version\":{},\"capabilities\":[]}}\r\n".utf8), to: fd)
        let line = try readLine(fd)
        let request = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        guard request["execute"] as? String == "qmp_capabilities" else {
            throw FixtureSocketError("expected qmp_capabilities")
        }
        let id = request["id"] as? Int ?? 1
        let response = try JSONSerialization.data(withJSONObject: ["return": [:], "id": id])
        try write(response + Data([0x0A]), to: fd)
        completed.signal()
        hold(fd)
    }

    private func serveVNC(_ fd: Int32) throws {
        try write(Data("RFB 003.008\n".utf8), to: fd)
        _ = try readExactly(12, from: fd)
        try write(Data([1, 1]), to: fd)
        _ = try readExactly(1, from: fd)
        try write(Data([0, 0, 0, 0]), to: fd)
        _ = try readExactly(1, from: fd)
        var serverInit = Data([0, 1, 0, 1])
        serverInit.append(Data(repeating: 0, count: 20))
        try write(serverInit, to: fd)
        _ = try readExactly(20, from: fd)  // pixel format
        _ = try readExactly(12, from: fd)  // encodings
        _ = try readExactly(10, from: fd)  // framebuffer update request
        completed.signal()
        hold(fd)
    }

    private func hold(_ fd: Int32) {
        while true {
            var byte: UInt8 = 0
            if Darwin.recv(fd, &byte, 1, 0) <= 0 { return }
        }
    }

    private func readLine(_ fd: Int32) throws -> Data {
        var line = Data()
        while line.count < 4096 {
            let byte = try readExactly(1, from: fd)
            line.append(byte)
            if byte.first == 0x0A { return line }
        }
        throw FixtureSocketError("line too long")
    }

    private func readExactly(_ count: Int, from fd: Int32) throws -> Data {
        var result = Data()
        while result.count < count {
            var bytes = [UInt8](repeating: 0, count: count - result.count)
            let received = bytes.withUnsafeMutableBufferPointer {
                Darwin.recv(fd, $0.baseAddress, $0.count, 0)
            }
            guard received > 0 else { throw FixtureSocketError("peer closed during fixture handshake") }
            result.append(contentsOf: bytes.prefix(received))
        }
        return result
    }

    private func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.send(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
                guard count > 0 else { throw FixtureSocketError("fixture send failed") }
                sent += count
            }
        }
    }
}

@Test func launchPlanConstructionIsInternalAndSessionScoped() throws {
    let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let launchPlanSource = try String(contentsOf: repository
        .appendingPathComponent("Packages/MirageKit/Sources/MirageKit/Runtime/LaunchPlan.swift"),
        encoding: .utf8)
    let sessionSource = try String(contentsOf: repository
        .appendingPathComponent("Packages/MirageKit/Sources/MirageKit/Runtime/DeviceSession.swift"),
        encoding: .utf8)
    let cliSource = try String(contentsOf: repository
        .appendingPathComponent("Packages/MirageKit/Sources/miragectl/MirageCTL.swift"),
        encoding: .utf8)
    #expect(!launchPlanSource.contains("public static func make(device:"))
    #expect(sessionSource.components(separatedBy: "LaunchPlan.make(").count - 1 == 1)
    #expect(cliSource.contains("let shellOverride: Bool? = args.flags.contains(\"no-shell\") ? false : nil"))
    #expect(cliSource.contains("try await s.start(shellOverride: shellOverride)"))
}

private final class EndpointFixture: @unchecked Sendable {
    let directory: URL
    let qmp: LocalEndpointServer
    let vnc: LocalEndpointServer
    let console: LocalEndpointServer
    let endpoints: DeviceEndpoints

    init(useTCP: Bool) throws {
        var base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let token = String(UUID().uuidString.prefix(16)).lowercased()
        while true {
            let candidate = base.appendingPathComponent("mirage-ep-\(token)", isDirectory: true)
            let longestPath = candidate.appendingPathComponent("qmp-aux.sock").path
            if longestPath.utf8.count < DeviceEndpoints.unixSocketPathCapacity {
                directory = candidate
                break
            }
            let parent = base.deletingLastPathComponent()
            guard parent.path != base.path else { throw FixtureSocketError("no short temporary ancestor for Unix fixtures") }
            base = parent
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        qmp = try LocalEndpointServer(kind: .qmp, useTCP: useTCP,
                                      unixPath: directory.appendingPathComponent("qmp.sock").path)
        vnc = try LocalEndpointServer(kind: .vnc, useTCP: useTCP,
                                      unixPath: directory.appendingPathComponent("vnc.sock").path)
        console = try LocalEndpointServer(kind: .console, useTCP: useTCP,
                                          unixPath: directory.appendingPathComponent("console.sock").path)
        endpoints = DeviceEndpoints(qmp: qmp.endpoint,
                                    qmpAux: useTCP ? .tcp(1) : .unix(directory.appendingPathComponent("qmp-aux.sock").path),
                                    vnc: vnc.endpoint,
                                    console: console.endpoint,
                                    gdb: useTCP ? .tcp(2) : .unix(directory.appendingPathComponent("gdb.sock").path))
        qmp.start()
        vnc.start()
        console.start()
    }

    func close() {
        qmp.close()
        vnc.close()
        console.close()
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { close() }
}
#endif

private struct FixtureSocketError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func acceptsRuntimeRecordJSON(_ object: [String: Any]) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
    return (try? MirageLibrary.decoder.decode(RuntimeRecord.self, from: data)) != nil
}

private struct LaunchFixture {
    let root: URL
    let library: MirageLibrary
    let device: VirtualDevice
    let profile: DeviceProfile
    let firmware: Firmware

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirage-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
        profile = DeviceProfile(
            id: "test-profile", name: "Test", family: .watch, chip: "best1700", qemuBoard: "q64gl",
            productPrefixes: ["miwear.watch.test"],
            screen: .init(width: 1, height: 1, shape: .roundedRect), buttons: [],
            storage: .init(mainNOR: false, factory: .init(flash: .sensorNOR, offset: 0,
                                                          blockSize: 1, blockCount: 1, ioSize: 1,
                                                          diskVersion: 0x00020000)),
            consoleUART: 0, defaults: .init(didPrefix: "1", psnPrefix: "T"), accent: "#000000")
        firmware = Firmware(id: "test-firmware", product: "miwear.watch.test", version: "1",
                            chip: "best1700", buildDate: nil, customerVersion: nil,
                            importedAt: Date(timeIntervalSince1970: 0), source: .imported(path: "/fixture"),
                            images: [:], releaseNotes: nil)
        device = VirtualDevice(name: "Test", profileID: profile.id, firmwareID: firmware.id,
                               identity: .init(did: "1", serial: "T", bluetoothAddress: "02:00:00:00:00:01"),
                               binding: .init(bound: false, authKey: "", userID: "", beaconKey: "", irKey: "", seqnum: ""),
                               options: .init(shell: true, bluetoothBridge: false))
        let firmwareDirectory = library.firmwareDirectory(firmware.id)
        try FileManager.default.createDirectory(at: firmwareDirectory, withIntermediateDirectories: true)
        try Data().write(to: firmwareDirectory.appendingPathComponent("vela_ap.bin"))
    }

    func close() {
        try? FileManager.default.removeItem(at: root)
    }

    func launchPlan(endpoints: DeviceEndpoints) throws -> LaunchPlan {
        try LaunchPlan.make(device: device, profile: profile, firmware: firmware, library: library,
                            qemu: URL(fileURLWithPath: "/fixture/qemu-system-arm"), endpoints: endpoints)
    }

    func persist() throws {
        try library.saveProfile(profile)
        try library.saveFirmware(firmware)
        let launchLock = try DeviceLaunchLock.acquire(for: library.paths(for: device))
        defer { launchLock.release() }
        try library.saveDevice(device, whileHolding: launchLock)
    }

    func requirements(imageByteCounts: [DeviceStorage.ImageFile.Role: Int64] = [:],
                      factoryProperties: [FactoryIdentity.Property] = []) -> DeviceStorage.VerificationRequirements {
        DeviceStorage.VerificationRequirements(expectedProfile: profile,
                                               imageByteCounts: imageByteCounts,
                                               contentFirmwareID: firmware.id,
                                               factoryProperties: factoryProperties,
                                               library: library, deviceID: device.id)
    }

    func persistVerifiedSensorStorage() throws -> (
        profile: DeviceProfile,
        device: VirtualDevice,
        requirements: DeviceStorage.VerificationRequirements,
        imageBytes: Data
    ) {
        var verifiedProfile = profile
        verifiedProfile.storage = .init(mainNOR: false, sensorNORSize: 16384,
                                        factory: .init(flash: .sensorNOR, offset: 0, blockSize: 4096,
                                                       blockCount: 4, ioSize: 16, diskVersion: 0x00020000))
        var verifiedDevice = device
        let properties = ImageBuilder.factoryProperties(identity: verifiedDevice.identity,
                                                         binding: verifiedDevice.binding)
        let paths = library.paths(for: verifiedDevice)
        try library.saveProfile(verifiedProfile)
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try ImageBuilder.createErasedNOR(at: paths.sensorNOR, size: 16384)
        try ImageBuilder.writeFactory(into: paths.sensorNOR, part: verifiedProfile.storage.factory,
                                      properties: properties)
        verifiedDevice.storage.builtAt = Date(timeIntervalSince1970: 1)
        verifiedDevice.storage.contentFirmwareID = firmware.id
        verifiedDevice.storage.factoryProperties = properties
        try library.saveFirmware(firmware)
        let deviceLock = try DeviceLaunchLock.acquire(for: paths)
        defer { deviceLock.release() }
        try library.saveDevice(verifiedDevice, whileHolding: deviceLock)
        let requirements = DeviceStorage.VerificationRequirements(
            expectedProfile: verifiedProfile, imageByteCounts: [.sensorNOR: 16384],
            contentFirmwareID: firmware.id, factoryProperties: properties,
            library: library, deviceID: verifiedDevice.id)
        return (verifiedProfile, verifiedDevice, requirements,
                try Data(contentsOf: paths.sensorNOR))
    }
}

@MainActor @Test func q64glStartWithoutRequirementsRejectsBeforeMetadataOrProcessSpawn() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let devicePath = fixture.library.deviceDirectory(fixture.device.id).appendingPathComponent("device.json")
    let originalMetadata = try Data(contentsOf: devicePath)
    let runtimeRecord = fixture.library.paths(for: fixture.device).runtimeFile
    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library)

    var rejected = false
    do {
        try await session.start(qemu: URL(fileURLWithPath: "/usr/bin/true"))
    } catch {
        rejected = error.localizedDescription.localizedCaseInsensitiveContains("evidence")
    }

    #expect(rejected)
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(try Data(contentsOf: devicePath) == originalMetadata)
    #expect(!FileManager.default.fileExists(atPath: runtimeRecord.path))
}

@Test func shutdownCleanupCannotDeleteSuccessorRuntime() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: paths.runtime) }
    let deviceLock = try DeviceLaunchLock.acquire(for: paths)
    defer { deviceLock.release() }

    let endpoints = DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5900),
                                    console: .tcp(6103), gdb: .tcp(6104))
    let successor = RuntimeRecord(pid: Int32.max - 100, qemu: "/fixture/qemu", startedAt: Date(),
                                  bluetoothPort: nil, shell: false, commandLine: "successor",
                                  endpoints: endpoints, launchID: UUID())
    try successor.write(to: paths.runtimeFile)
    let before = try Data(contentsOf: paths.runtimeFile)

    var refused = false
    do {
        try RuntimeOwnerCleanup.removeIfOwned(library: fixture.library, deviceID: fixture.device.id,
                                              pid: successor.pid - 1, launchID: UUID(),
                                              whileHolding: deviceLock)
    } catch {
        refused = true
    }

    #expect(refused)
    #expect(try Data(contentsOf: paths.runtimeFile) == before)
}

@MainActor @Test func sessionStartPreservesLogsAndSocketsWhenRuntimeRecordIsLiveOrMalformed() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    try FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: true)
    let consoleBytes = Data("previous console".utf8)
    let qemuBytes = Data("previous qemu".utf8)
    let previousBytes = Data("preserve previous boot".utf8)
    let socketBytes = Data("not a socket; must not be touched before owner validation".utf8)
    try consoleBytes.write(to: paths.consoleLog)
    try qemuBytes.write(to: paths.qemuLog)
    let previous = paths.logs.appendingPathComponent("Previous Boot", isDirectory: true)
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try previousBytes.write(to: previous.appendingPathComponent("console.log"))
    try socketBytes.write(to: paths.qmpSocket)
    let deviceMetadata = try Data(contentsOf: paths.root.appendingPathComponent("device.json"))
    let profileMetadata = try Data(contentsOf: fixture.library.profilesDirectory
        .appendingPathComponent("\(fixture.profile.id).json"))
    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library)

    for ownerBytes in [Data("{malformed".utf8), Data("{\"pid\":\(getpid()),\"unknown\":true}".utf8)] {
        try ownerBytes.write(to: paths.runtimeFile)
        do {
            try await session.start(qemu: URL(fileURLWithPath: "/usr/bin/true"))
            #expect(Bool(false), "Malformed runtime owner must reject start")
        } catch { }
        #expect(session.state == .stopped)
        #expect(session.pid == nil)
        #expect(try Data(contentsOf: paths.runtimeFile) == ownerBytes)
        #expect(try Data(contentsOf: paths.consoleLog) == consoleBytes)
        #expect(try Data(contentsOf: paths.qemuLog) == qemuBytes)
        #expect(try Data(contentsOf: previous.appendingPathComponent("console.log")) == previousBytes)
        #expect(try Data(contentsOf: paths.qmpSocket) == socketBytes)
        #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == deviceMetadata)
        #expect(try Data(contentsOf: fixture.library.profilesDirectory
            .appendingPathComponent("\(fixture.profile.id).json")) == profileMetadata)
    }

    #if os(Windows)
    let endpoints = DeviceEndpoints(
        qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5900),
        console: .tcp(6103), gdb: .tcp(6104))
    #else
    let endpoints = DeviceEndpoints(
        qmp: .unix(paths.runtime.appendingPathComponent("missing-qmp.sock").path),
        qmpAux: .unix(paths.runtime.appendingPathComponent("missing-qmp-aux.sock").path),
        vnc: .unix(paths.runtime.appendingPathComponent("missing-vnc.sock").path),
        console: .unix(paths.runtime.appendingPathComponent("missing-console.sock").path),
        gdb: .unix(paths.runtime.appendingPathComponent("missing-gdb.sock").path))
    #endif
    let live = RuntimeRecord(pid: getpid(), qemu: HostProcess.executablePath(getpid()) ?? "/usr/bin/true",
                              startedAt: Date(), bluetoothPort: nil, shell: false,
                              commandLine: "live fixture", endpoints: endpoints, launchID: UUID())
    try live.write(to: paths.runtimeFile)
    let liveBytes = try Data(contentsOf: paths.runtimeFile)
    // A valid live owner is adopted instead of spawning or rewriting its metadata/logs.
    try await session.start(qemu: URL(fileURLWithPath: "/usr/bin/true"))
    #expect(session.state == .running)
    #expect(session.pid == live.pid)
    #expect(try Data(contentsOf: paths.runtimeFile) == liveBytes)
    #expect(try Data(contentsOf: paths.consoleLog) == consoleBytes)
    #expect(try Data(contentsOf: paths.qemuLog) == qemuBytes)
    #expect(try Data(contentsOf: previous.appendingPathComponent("console.log")) == previousBytes)
    #expect(try Data(contentsOf: paths.qmpSocket) == socketBytes)
    #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == deviceMetadata)
}

@MainActor @Test func startRevalidatesRequiredStorageUnderLaunchLockAfterEarlierPreflight() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let prepared = try fixture.persistVerifiedSensorStorage()
    let paths = fixture.library.paths(for: prepared.device)
    let requirements = prepared.requirements
    let storage = DeviceStorage(library: fixture.library)
    let context = try fixture.library.lockDeviceAndProfile(prepared.device.id)
    #expect(try storage.verifyExistingImages(of: context.device, currentProfile: context.profile,
                                               requirements: requirements,
                                               whileHoldingDevice: context.deviceLock,
                                               whileHoldingProfile: context.profileLock) == .verified)
    context.release()

    try MirageLibrary.writeAtomically(Data(repeating: 0, count: 16384), to: paths.sensorNOR)
    let corrupted = try Data(contentsOf: paths.sensorNOR)
    let metadata = try Data(contentsOf: paths.root.appendingPathComponent("device.json"))
    let session = DeviceSession(deviceID: prepared.device.id, library: fixture.library)
    var rejected = false
    var launchFailure: String?
    do {
        try await session.start(qemu: URL(fileURLWithPath: "/usr/bin/true"),
                                requiredStorage: requirements)
    } catch {
        rejected = true
        launchFailure = error.localizedDescription
    }

    #expect(rejected)
    #expect(launchFailure?.localizedCaseInsensitiveContains("factory") == true,
            "Expected storage verification failure; observed: \(launchFailure ?? "no error")")
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(try Data(contentsOf: paths.sensorNOR) == corrupted)
    #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == metadata)
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
    #expect(!FileManager.default.fileExists(atPath: paths.stdoutLog.path))
}

private func makeFakeQEMU(_ fixture: LaunchFixture, fileName: String, script: String) throws -> URL {
    let url = fixture.root.appendingPathComponent(fileName)
    try Data(script.utf8).write(to: url)
    #if !os(Windows)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    #endif
    return url
}

private struct RunningFakeQEMU {
    let process: Process
    let input: Pipe

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }
}

private func startFakeQEMU(_ fixture: LaunchFixture, workingDirectory: URL,
                           blockdev: String) throws -> RunningFakeQEMU {
    let script = try makeFakeQEMU(fixture, fileName: "fake-qemu-relative-path", script: "#!/bin/sh\nread line\n")
    let process = Process()
    let input = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script.path, "-blockdev", blockdev]
    process.currentDirectoryURL = workingDirectory
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return RunningFakeQEMU(process: process, input: input)
}

private func ownerGateFailureForSnapshot(_ fixture: LaunchFixture,
                                         arguments: [String],
                                         workingDirectory: String? = nil) throws -> String? {
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    let lock = try DeviceLaunchLock.acquire(for: paths)
    defer { lock.release() }
    let snapshot = HostProcess.ProcessSnapshot(pid: getpid(),
                                              executablePath: "/fixture/qemu-system-arm",
                                              arguments: arguments,
                                              workingDirectory: workingDirectory)
    do {
        try RuntimeOwnerGate.requireInactive(library: fixture.library, device: fixture.device,
                                             whileHolding: lock, processSnapshots: { [snapshot] })
        return nil
    } catch {
        return error.localizedDescription
    }
}

private func repositoryRootForSourceTests() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func sourceSection(_ source: String, from startMarker: String,
                           to endMarker: String) throws -> String {
    guard let start = source.range(of: startMarker),
          let end = source[start.upperBound...].range(of: endMarker) else {
        throw FixtureSocketError("Cannot find source section \(startMarker) .. \(endMarker)")
    }
    return String(source[start.upperBound..<end.lowerBound])
}

private func validatesBefore(_ source: String, actions: [String]) -> Bool {
    guard let validation = source.range(of: "validateHostOutputDestination") else { return false }
    return actions.allSatisfy { action in
        guard let actionRange = source.range(of: action) else { return false }
        return validation.lowerBound < actionRange.lowerBound
    }
}

#if DEBUG && canImport(Darwin)
private final class ShutdownLifecycleProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var alive: Bool
    private var terminateCount = 0
    private var forceKillCount = 0

    init(alive: Bool) { self.alive = alive }

    func operations() -> LifecycleOperations {
        LifecycleOperations(
            isAlive: { [self] _ in lock.withLock { alive } },
            terminate: { [self] _ in lock.withLock { terminateCount += 1 } },
            forceKill: { [self] _ in lock.withLock { forceKillCount += 1 } },
            sleep: { seconds in
                let nanoseconds = UInt64(max(0, min(seconds, 1)) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        )
    }

    func counts() -> (terminate: Int, forceKill: Int) {
        lock.withLock { (terminateCount, forceKillCount) }
    }
}

private func assertRuntimeSocket(_ url: URL) {
    var info = stat()
    #expect(lstat(url.path, &info) == 0, "Expected runtime path to remain")
    #expect((info.st_mode & S_IFMT) == S_IFSOCK, "Expected a retained Unix socket")
}

@Test func qmpQuitRequestTimeoutClearsPendingContinuation() async throws {
    let fixture = try EndpointFixture(useTCP: false)
    defer { fixture.close() }
    let qmp = try await QMPClient.connect(fixture.qmp.endpoint)
    defer { qmp.close() }
    #expect(fixture.qmp.waitForProtocol())

    let started = ContinuousClock.now
    var timeoutObserved = false
    do {
        _ = try await qmp.execute("quit", timeout: 0.05)
    } catch {
        timeoutObserved = error.localizedDescription.localizedCaseInsensitiveContains("timed out")
    }
    let elapsed = started.duration(to: .now)

    #expect(timeoutObserved)
    #expect(elapsed < .seconds(1))
    #expect(qmp.pendingRequestCountForTesting == 0)
}

@MainActor @Test func shutdownBoundsFinalKillWaitAndPreservesOwner() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    #expect(!FileManager.default.fileExists(atPath: paths.runtime.path))
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: false)
    let qmpSocket = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.qmpSocket.path)
    let qmpAuxSocket = try LocalEndpointServer(kind: .console, useTCP: false,
                                               unixPath: paths.runtime.appendingPathComponent("qmp-aux.sock").path)
    let vncSocket = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.vncSocket.path)
    let consoleSocket = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.consoleSocket.path)
    let gdbSocket = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.gdbSocket.path)
    let listeners = [qmpSocket, qmpAuxSocket, vncSocket, consoleSocket, gdbSocket]
    defer { try? FileManager.default.removeItem(at: paths.runtime) }
    defer { listeners.forEach { $0.close() } }
    let endpoints = DeviceEndpoints(qmp: qmpSocket.endpoint, qmpAux: qmpAuxSocket.endpoint,
                                    vnc: vncSocket.endpoint, console: consoleSocket.endpoint,
                                    gdb: gdbSocket.endpoint)
    let pid = Int32.max - 100
    let launchID = UUID()
    let record = RuntimeRecord(pid: pid, qemu: "/fixture/qemu", startedAt: Date(),
                               bluetoothPort: nil, shell: false, commandLine: "shutdown fixture",
                               endpoints: endpoints, launchID: launchID)
    try record.write(to: paths.runtimeFile)
    let originalRecord = try Data(contentsOf: paths.runtimeFile)
    let probe = ShutdownLifecycleProbe(alive: true)
    let waits = ShutdownWaits(qmpQuit: 0.02, gracefulExit: 0.02,
                              afterTerminate: 0.02, afterForceKill: 0.02)
    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library,
                                lifecycleOperations: probe.operations(), shutdownWaits: waits)
    session.installRuntimeForTesting(pid: pid, launchID: launchID, endpoints: endpoints)

    let started = ContinuousClock.now
    var shutdownRejected = false
    do {
        try await session.shutdown()
    } catch {
        shutdownRejected = error.localizedDescription.localizedCaseInsensitiveContains("still alive")
    }
    #expect(shutdownRejected)
    #expect(started.duration(to: .now) < .seconds(5))
    #expect(session.state == .stopping)
    #expect(session.pid == pid)
    #expect(session.launchIDForTesting == launchID)
    #expect(try Data(contentsOf: paths.runtimeFile) == originalRecord)
    assertRuntimeSocket(paths.qmpSocket)
    assertRuntimeSocket(paths.runtime.appendingPathComponent("qmp-aux.sock"))
    assertRuntimeSocket(paths.vncSocket)
    assertRuntimeSocket(paths.consoleSocket)
    assertRuntimeSocket(paths.gdbSocket)

    let forceStarted = ContinuousClock.now
    var forceQuitRejected = false
    do {
        try await session.forceQuit()
    } catch {
        forceQuitRejected = error.localizedDescription.localizedCaseInsensitiveContains("still alive")
    }
    #expect(forceQuitRejected)
    #expect(forceStarted.duration(to: .now) < .seconds(5))
    #expect(session.state == .stopping)
    #expect(session.pid == pid)
    #expect(session.launchIDForTesting == launchID)
    #expect(try Data(contentsOf: paths.runtimeFile) == originalRecord)
    assertRuntimeSocket(paths.qmpSocket)
    assertRuntimeSocket(paths.runtime.appendingPathComponent("qmp-aux.sock"))
    assertRuntimeSocket(paths.vncSocket)
    assertRuntimeSocket(paths.consoleSocket)
    assertRuntimeSocket(paths.gdbSocket)
    #expect(probe.counts().terminate == 1)
    #expect(probe.counts().forceKill == 2)
}

@MainActor @Test func shutdownCleanupFailureRetainsSessionForRetry() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    #expect(!FileManager.default.fileExists(atPath: paths.runtime.path))
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: false)

    let qmp = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.qmpSocket.path)
    let qmpAux = try LocalEndpointServer(kind: .console, useTCP: false,
                                         unixPath: paths.runtime.appendingPathComponent("qmp-aux.sock").path)
    let vnc = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.vncSocket.path)
    let console = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.consoleSocket.path)
    let gdb = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.gdbSocket.path)
    let listeners = [qmp, qmpAux, vnc, console, gdb]
    defer { try? FileManager.default.removeItem(at: paths.runtime) }
    defer { listeners.forEach { $0.close() } }
    let endpoints = DeviceEndpoints(qmp: qmp.endpoint, qmpAux: qmpAux.endpoint, vnc: vnc.endpoint,
                                    console: console.endpoint, gdb: gdb.endpoint)
    try FileManager.default.removeItem(at: paths.gdbSocket)
    let malformedSocketBytes = Data("not a unix socket".utf8)
    try malformedSocketBytes.write(to: paths.gdbSocket)

    let pid = Int32.max - 101
    let launchID = UUID()
    let record = RuntimeRecord(pid: pid, qemu: "/fixture/qemu", startedAt: Date(),
                               bluetoothPort: nil, shell: false, commandLine: "cleanup fixture",
                               endpoints: endpoints, launchID: launchID)
    try record.write(to: paths.runtimeFile)
    let originalRecord = try Data(contentsOf: paths.runtimeFile)
    let probe = ShutdownLifecycleProbe(alive: false)
    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library,
                                lifecycleOperations: probe.operations(),
                                shutdownWaits: ShutdownWaits(qmpQuit: 0.02, gracefulExit: 0.02,
                                                             afterTerminate: 0.02, afterForceKill: 0.02))
    session.installRuntimeForTesting(pid: pid, launchID: launchID, endpoints: endpoints)

    var cleanupFailureObserved = false
    do {
        try await session.shutdown()
    } catch {
        cleanupFailureObserved = error.localizedDescription.contains("non-socket runtime path")
    }
    #expect(cleanupFailureObserved)
    #expect(session.state == .stopping)
    #expect(session.pid == pid)
    #expect(session.launchIDForTesting == launchID)
    #expect(try Data(contentsOf: paths.runtimeFile) == originalRecord)
    assertRuntimeSocket(paths.qmpSocket)
    assertRuntimeSocket(paths.runtime.appendingPathComponent("qmp-aux.sock"))
    assertRuntimeSocket(paths.vncSocket)
    assertRuntimeSocket(paths.consoleSocket)
    #expect(try Data(contentsOf: paths.gdbSocket) == malformedSocketBytes)

    listeners.forEach { $0.close() }
    try FileManager.default.removeItem(at: paths.runtime)
    try await session.shutdown()
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(session.launchIDForTesting == nil)
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
}

@MainActor @Test func failedLaunchCleanupFailureRetainsSessionForRetry() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let prepared = try fixture.persistVerifiedSensorStorage()
    let paths = fixture.library.paths(for: prepared.device)
    let badSocketBytes = Data("not a socket".utf8)
    let fake = try makeFakeQEMU(
        fixture, fileName: "fake-qemu-cleanup-failure",
        script: "#!/bin/sh\nprintf '%s' 'not a socket' > '\(paths.gdbSocket.path)'\nexit 0\n")
    let session = DeviceSession(deviceID: prepared.device.id, library: fixture.library)

    var cleanupFailure: String?
    do {
        try await session.start(qemu: fake, shellOverride: false,
                                requiredStorage: prepared.requirements)
    } catch {
        cleanupFailure = error.localizedDescription
    }

    #expect(cleanupFailure?.contains("non-socket runtime path gdb.sock") == true,
            "Expected failed-launch owner cleanup to reject the fixture's non-socket endpoint")
    #expect(session.state == .stopping)
    #expect(session.pid != nil)
    let owner = try RuntimeRecord.readChecked(from: paths.runtimeFile)
    #expect(owner != nil)
    #expect(session.pid == owner?.pid)
    #expect(session.launchIDForTesting == owner?.launchID)
    #expect(try Data(contentsOf: paths.gdbSocket) == badSocketBytes)

    try FileManager.default.removeItem(at: paths.gdbSocket)
    try await session.shutdown()
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(session.launchIDForTesting == nil)
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
}

@MainActor @Test func naturalExitCleanupFailureRetainsOwnerAndSocketsForRetry() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: false)

    let qmp = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.qmpSocket.path)
    let qmpAux = try LocalEndpointServer(kind: .console, useTCP: false,
                                         unixPath: paths.runtime.appendingPathComponent("qmp-aux.sock").path)
    let vnc = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.vncSocket.path)
    let console = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.consoleSocket.path)
    let gdb = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.gdbSocket.path)
    var listeners = [qmp, qmpAux, vnc, console, gdb]
    defer { listeners.forEach { $0.close() } }

    let endpoints = DeviceEndpoints(qmp: qmp.endpoint, qmpAux: qmpAux.endpoint,
                                    vnc: vnc.endpoint, console: console.endpoint, gdb: gdb.endpoint)
    try FileManager.default.removeItem(at: paths.gdbSocket)
    let malformedSocketBytes = Data("not a socket".utf8)
    try malformedSocketBytes.write(to: paths.gdbSocket)
    let pid = Int32.max - 206
    let launchID = UUID()
    let owner = RuntimeRecord(pid: pid, qemu: "/fixture/qemu", startedAt: Date(),
                              bluetoothPort: nil, shell: false, commandLine: "natural exit fixture",
                              endpoints: endpoints, launchID: launchID)
    try owner.write(to: paths.runtimeFile)
    let ownerBytes = try Data(contentsOf: paths.runtimeFile)
    let probe = ShutdownLifecycleProbe(alive: false)
    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library,
                                lifecycleOperations: probe.operations(),
                                shutdownWaits: ShutdownWaits(qmpQuit: 0.02, gracefulExit: 0.02,
                                                             afterTerminate: 0.02, afterForceKill: 0.02))
    session.installRuntimeForTesting(pid: pid, launchID: launchID, endpoints: endpoints)

    await session.cleanupExitedOwnerForTesting(pid: pid, launchID: launchID)

    #expect(session.state == .stopping)
    #expect(session.pid == pid)
    #expect(session.launchIDForTesting == launchID)
    #expect(try Data(contentsOf: paths.runtimeFile) == ownerBytes)
    assertRuntimeSocket(paths.qmpSocket)
    assertRuntimeSocket(paths.runtime.appendingPathComponent("qmp-aux.sock"))
    assertRuntimeSocket(paths.vncSocket)
    assertRuntimeSocket(paths.consoleSocket)
    #expect(try Data(contentsOf: paths.gdbSocket) == malformedSocketBytes)

    listeners.forEach { $0.close() }
    for socket in [paths.qmpSocket, paths.runtime.appendingPathComponent("qmp-aux.sock"),
                   paths.vncSocket, paths.consoleSocket, paths.gdbSocket] {
        try FileManager.default.removeItem(at: socket)
    }
    let retryQMP = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.qmpSocket.path)
    let retryQMPAux = try LocalEndpointServer(kind: .console, useTCP: false,
                                              unixPath: paths.runtime.appendingPathComponent("qmp-aux.sock").path)
    let retryVNC = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.vncSocket.path)
    let retryConsole = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.consoleSocket.path)
    let retryGDB = try LocalEndpointServer(kind: .console, useTCP: false, unixPath: paths.gdbSocket.path)
    listeners = [retryQMP, retryQMPAux, retryVNC, retryConsole, retryGDB]

    await session.cleanupExitedOwnerForTesting(pid: pid, launchID: launchID)
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(session.launchIDForTesting == nil)
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
    #expect([paths.qmpSocket, paths.runtime.appendingPathComponent("qmp-aux.sock"),
             paths.vncSocket, paths.consoleSocket, paths.gdbSocket]
        .allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}
#endif

#if canImport(Darwin)
@Test func ownerGateRejectsQEMUReferencingManagedPathsWithoutRuntimeRecord() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let prepared = try fixture.persistVerifiedSensorStorage()
    let paths = fixture.library.paths(for: prepared.device)
    let metadataURL = paths.root.appendingPathComponent("device.json")
    let profileURL = fixture.library.profilesDirectory.appendingPathComponent("\(fixture.profile.id).json")
    let metadata = try Data(contentsOf: metadataURL)
    let profile = try Data(contentsOf: profileURL)
    let script = try makeFakeQEMU(fixture, fileName: "qemu-system-arm", script: "#!/bin/sh\nread line\n")
    let child = Process()
    let input = Pipe()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = [script.path, "-drive", "file=\(paths.sensorNOR.path),format=raw", "-qmp", "unix:\(paths.qmpSocket.path),server=on"]
    child.standardInput = input
    try child.run()
    defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
    let lock = try DeviceLaunchLock.acquire(for: paths)
    defer { lock.release() }
    var rejected = false
    do { try RuntimeOwnerGate.requireInactive(library: fixture.library, device: prepared.device, whileHolding: lock) }
    catch { rejected = true }
    #expect(rejected, "Live QEMU candidate referencing managed paths must be rejected")
    #expect(try Data(contentsOf: paths.sensorNOR) == prepared.imageBytes)
    #expect(try Data(contentsOf: metadataURL) == metadata)
    #expect(try Data(contentsOf: profileURL) == profile)
}

@Test func ownerGateIgnoresUnrelatedProcesses() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let lock = try DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device))
    defer { lock.release() }
    try RuntimeOwnerGate.requireInactive(library: fixture.library, device: fixture.device, whileHolding: lock)
}

@Test func ownerGateFailsClosedOnIncompleteProcessSnapshot() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    let lock = try DeviceLaunchLock.acquire(for: paths)
    defer { lock.release() }

    var enumerationRejected = false
    do {
        try RuntimeOwnerGate.requireInactive(library: fixture.library, device: fixture.device,
                                             whileHolding: lock, processSnapshots: {
            throw FixtureSocketError("injected process enumeration failure")
        })
    } catch {
        enumerationRejected = true
    }
    #expect(enumerationRejected, "An incomplete process enumeration must reject offline access")

    let unverifiableCandidate = HostProcess.ProcessSnapshot(
        pid: getpid(), executablePath: nil,
        arguments: ["qemu-system-arm", "-drive", "file=\(paths.nor.path),format=raw"])
    var candidateRejected = false
    do {
        try RuntimeOwnerGate.requireInactive(library: fixture.library, device: fixture.device,
                                             whileHolding: lock, processSnapshots: {
            [unverifiableCandidate]
        })
    } catch {
        candidateRejected = true
    }
    #expect(candidateRejected, "A QEMU candidate without a verifiable executable must reject offline access")
}

@Test func ownerGateRejectsQEMUBlockdevFilenameKeyValueReference() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let path = fixture.library.paths(for: fixture.device).nor.path
    let failure = try ownerGateFailureForSnapshot(
        fixture, arguments: ["qemu-system-arm", "-blockdev", "driver=file,filename=\(path),node-name=managed"])
    #expect(failure != nil, "-blockdev filename= must be treated as a managed image reference")
}

@Test func ownerGateRejectsQEMUBlockdevJSONFilenameReference() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let path = fixture.library.paths(for: fixture.device).nor.path
    let value: [String: Any] = [
        "driver": "raw",
        "file": ["driver": "file", "filename": path],
        "node-name": "managed",
    ]
    let json = String(data: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
                      encoding: .utf8)!
    let failure = try ownerGateFailureForSnapshot(
        fixture, arguments: ["qemu-system-arm", "-blockdev", json])
    #expect(failure != nil, "Nested JSON -blockdev filename must be treated as a managed image reference")
}

@Test func hostProcessSnapshotsCaptureQEMUCandidateWorkingDirectory() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let paths = fixture.library.paths(for: fixture.device)
    let child = try startFakeQEMU(fixture, workingDirectory: paths.root,
                                  blockdev: "driver=file,filename=nor.img,node-name=managed")
    defer { child.close() }
    let observed = try HostProcess.processSnapshots().first { $0.pid == child.process.processIdentifier }
    #expect(observed != nil)
    #expect(observed?.arguments.contains(where: { $0.contains("fake-qemu-relative-path") }) == true)
    let observedWorkingDirectory = observed?.workingDirectory.map {
        URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
    }
    let expectedWorkingDirectory = paths.root.resolvingSymlinksInPath().standardizedFileURL.path
    #expect(observedWorkingDirectory == expectedWorkingDirectory)
    #expect(observed?.arguments.contains("-blockdev") == true)
    #expect(observed?.arguments.contains(where: { $0.contains("filename=nor.img") }) == true)
}

@Test func ownerGateRejectsQEMURelativeManagedPathResolvedFromWorkingDirectory() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    let failure = try ownerGateFailureForSnapshot(
        fixture, arguments: ["qemu-system-arm", "-blockdev", "driver=file,filename=nor.img"],
        workingDirectory: paths.root.path)
    #expect(failure?.contains("nor.img") == true,
            "A relative path resolving inside Devices must block offline access")
}

@Test func ownerGateFailsClosedForUnresolvableRelativeQEMUPath() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let failure = try ownerGateFailureForSnapshot(
        fixture, arguments: ["qemu-system-arm", "-blockdev", "driver=file,filename=nor.img"])
    #expect(failure != nil, "A relative path without a verifiable process working directory must fail closed")
}

@Test func ownerGateAllowsQEMURelativePathOutsideManagedDevice() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    try fixture.persist()
    let outsideImage = fixture.root.appendingPathComponent("outside.img")
    try Data("fixture-only external image".utf8).write(to: outsideImage)
    let failure = try ownerGateFailureForSnapshot(
        fixture, arguments: ["qemu-system-arm", "-blockdev", "driver=file,filename=outside.img"],
        workingDirectory: fixture.root.path)
    #expect(failure == nil, "A resolvable relative path outside the managed device should remain allowed")
}

@Test func userSelectedHostExportsValidateManagedDestinationBeforeWriting() throws {
    let repository = repositoryRootForSourceTests()
    let cli = try String(contentsOf: repository.appendingPathComponent("Packages/MirageKit/Sources/miragectl/MirageCTL.swift"),
                         encoding: .utf8)
    let browser = try String(contentsOf: repository.appendingPathComponent("App/Model/FileBrowser.swift"),
                             encoding: .utf8)
    let screenshot = try sourceSection(cli, from: "case \"screenshot\":", to: "case \"tap\", \"swipe\":")
    let get = try sourceSection(cli, from: "case \"get\":", to: "case \"put\":")
    let download = try sourceSection(browser, from: "func download(_ entries: [GuestEntry], to folder: URL)",
                                     to: "func save(_ entry: GuestEntry, as url: URL)")
    let save = try sourceSection(browser, from: "func save(_ entry: GuestEntry, as url: URL)",
                                 to: "private nonisolated static func copyOut(")
    let copyOut = try sourceSection(browser, from: "private nonisolated static func copyOut(",
                                    to: "func createFolder(")

    #expect(validatesBefore(screenshot, actions: ["write(to:"]),
            "miragectl screenshot must validate its chosen host output path")
    #expect(validatesBefore(get, actions: ["write(to:"]),
            "miragectl fs get must validate its chosen host output path")
    #expect(validatesBefore(download, actions: ["withFileSystem"]),
            "FileBrowser downloads must validate the selected destination folder")
    #expect(validatesBefore(save, actions: ["write(to:"]),
            "FileBrowser save must validate its chosen output URL")
    #expect(validatesBefore(copyOut, actions: ["createDirectory(at:", "write(to:"]),
            "Recursive FileBrowser downloads must validate every output URL before creating or writing it")
}
#endif

@MainActor @Test func endpointBindFailureLeavesDeviceAndStorageUnchanged() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let prepared = try fixture.persistVerifiedSensorStorage()
    let paths = fixture.library.paths(for: prepared.device)
    let metadata = try Data(contentsOf: paths.root.appendingPathComponent("device.json"))
    let profileMetadata = try Data(contentsOf: fixture.library.profilesDirectory
        .appendingPathComponent("\(fixture.profile.id).json"))
    #if os(Windows)
    let fake = try makeFakeQEMU(fixture, fileName: "fake-qemu-bind-failure.cmd",
                                script: "@echo bind: Address already in use 1>&2\r\n@exit /b 1\r\n")
    #else
    let fake = try makeFakeQEMU(fixture, fileName: "fake-qemu-bind-failure",
                                script: "#!/bin/sh\nprintf 'bind: Address already in use\\n' >&2\nexit 1\n")
    #endif
    let session = DeviceSession(deviceID: prepared.device.id, library: fixture.library)
    var rejected = false
    var launchFailure: String?
    do {
        try await session.start(qemu: fake, shellOverride: false,
                                requiredStorage: prepared.requirements)
    } catch {
        rejected = true
        launchFailure = error.localizedDescription
    }
    #expect(rejected)
    #expect(launchFailure?.contains("Address already in use") == true,
            "Expected the fake QEMU bind failure; observed: \(launchFailure ?? "no error")")
    #expect(session.state == .stopped)
    #expect(session.pid == nil)
    #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == metadata)
    #expect(try Data(contentsOf: fixture.library.profilesDirectory
        .appendingPathComponent("\(fixture.profile.id).json")) == profileMetadata)
    #expect(FileManager.default.fileExists(atPath: paths.stdoutLog.path))
    #expect((try String(contentsOf: paths.stdoutLog, encoding: .utf8)).contains("Address already in use"))
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
    #expect(!FileManager.default.fileExists(atPath: paths.nor.path))
    #expect(try Data(contentsOf: paths.sensorNOR) == prepared.imageBytes)
}

@MainActor @Test func launchWaitsForRequiredEndpointsBeforeMetadataCommit() async throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let prepared = try fixture.persistVerifiedSensorStorage()
    let paths = fixture.library.paths(for: prepared.device)
    let metadata = try Data(contentsOf: paths.root.appendingPathComponent("device.json"))
    #if os(Windows)
    let fake = try makeFakeQEMU(fixture, fileName: "fake-qemu-no-endpoints.cmd",
                                script: "@ping -n 2 127.0.0.1 >nul\r\n@exit /b 1\r\n")
    #else
    let fake = try makeFakeQEMU(fixture, fileName: "fake-qemu-no-endpoints",
                                script: "#!/bin/sh\nexec /bin/sleep 0.25\n")
    #endif
    let session = DeviceSession(deviceID: prepared.device.id, library: fixture.library)
    var rejected = false
    do {
        try await session.start(qemu: fake, shellOverride: false,
                                requiredStorage: prepared.requirements)
    } catch { rejected = true }
    #expect(rejected)
    #expect(session.state == .stopped)
    #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == metadata)
    #expect(!FileManager.default.fileExists(atPath: paths.runtimeFile.path))
    #expect(!FileManager.default.fileExists(atPath: paths.nor.path))
    #expect(try Data(contentsOf: paths.sensorNOR) == prepared.imageBytes)
}

@Test func launchPlanUsesSingleThreadTCGOnlyForQ64GL() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let endpoints = DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5907),
                                    console: .tcp(6103), gdb: .tcp(6104))
    let q64gl = try fixture.launchPlan(endpoints: endpoints)
    let accel = try #require(q64gl.arguments.firstIndex(of: "-accel"))
    #expect(Array(q64gl.arguments.dropFirst(accel).prefix(2)) == ["-accel", "tcg,thread=single"])

    var q63 = fixture.profile
    q63.qemuBoard = "q63"
    let other = try LaunchPlan.make(device: fixture.device, profile: q63, firmware: fixture.firmware,
                                    library: fixture.library, qemu: q64gl.executable, endpoints: endpoints)
    #expect(!other.arguments.contains("-accel"))
}

@Test func launchPlanArgumentsAndRuntimeRecordPreserveInjectedEndpoints() throws {
    let endpointsJSON: [String: String] = [
        "qmp": "tcp:6101",
        "qmpAux": "tcp:6102",
        "vnc": "tcp:5900",
        "console": "tcp:6103",
        "gdb": "tcp:1234",
    ]
    let validRuntimeJSON: [String: Any] = [
        "pid": 1,
        "qemu": "/fixture/qemu-system-arm",
        "startedAt": "1970-01-01T00:00:00Z",
        "shell": false,
        "commandLine": "fixture",
        "endpoints": endpointsJSON,
        "launchID": UUID().uuidString,
    ]
    #expect(acceptsRuntimeRecordJSON(validRuntimeJSON))

    var missingLaunchID = validRuntimeJSON
    missingLaunchID["launchID"] = nil
    #expect(!acceptsRuntimeRecordJSON(missingLaunchID))

    var unknownRecordKey = validRuntimeJSON
    unknownRecordKey["untrustedOwner"] = "successor"
    #expect(!acceptsRuntimeRecordJSON(unknownRecordKey))

    var unknownEndpointKey = validRuntimeJSON
    var endpointsWithUnknownKey = endpointsJSON
    endpointsWithUnknownKey["unexpected"] = "unix:/tmp/extra.sock"
    unknownEndpointKey["endpoints"] = endpointsWithUnknownKey
    #expect(!acceptsRuntimeRecordJSON(unknownEndpointKey))

    var invalidEndpoint = validRuntimeJSON
    var endpointsWithInvalidPort = endpointsJSON
    endpointsWithInvalidPort["qmp"] = "tcp:65536"
    invalidEndpoint["endpoints"] = endpointsWithInvalidPort
    #expect(!acceptsRuntimeRecordJSON(invalidEndpoint))

    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    #if os(Windows)
    let endpointSets = [
        DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5907),
                        console: .tcp(6103), gdb: .tcp(6104)),
    ]
    #else
    let endpointSets = [
        DeviceEndpoints(qmp: .unix("/run/test/qmp.sock"), qmpAux: .unix("/run/test/qmp-aux.sock"),
                        vnc: .unix("/run/test/vnc.sock"), console: .unix("/run/test/console.sock"),
                        gdb: .unix("/run/test/gdb.sock")),
        DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5907),
                        console: .tcp(6103), gdb: .tcp(6104)),
    ]
    #endif

    for endpoints in endpointSets {
        let plan = try fixture.launchPlan(endpoints: endpoints)
        func option(_ name: String, occurrence: Int = 0) -> String? {
            var matches = [String]()
            for index in plan.arguments.indices where plan.arguments[index] == name {
                let valueIndex = plan.arguments.index(after: index)
                if valueIndex < plan.arguments.endIndex { matches.append(plan.arguments[valueIndex]) }
            }
            return matches.indices.contains(occurrence) ? matches[occurrence] : nil
        }
        #expect(option("-qmp", occurrence: 0) == endpoints.qmp.serverOption)
        #expect(option("-qmp", occurrence: 1) == endpoints.qmpAux.serverOption)
        #expect(option("-vnc") == endpoints.vnc.vncOption + ",share=force-shared")
        #expect(option("-chardev") == "socket,id=con,\(endpoints.console.chardevAddress),server=on,wait=off,logfile=\(LaunchPlan.escape(paths.consoleLog.path))")

        let record = RuntimeRecord(pid: 1, qemu: "/fixture/qemu-system-arm", startedAt: Date(timeIntervalSince1970: 0),
                                   bluetoothPort: nil, shell: false, commandLine: "fixture", endpoints: endpoints,
                                   launchID: UUID())
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(RuntimeRecord.self, from: encoded)
        #expect(decoded.endpoints == endpoints)
        #expect(decoded.endpoints(paths) == endpoints)
    }
}

#if canImport(Darwin)
@Test func attachConnectorUsesPersistedUnixEndpoints() async throws {
    try await assertAttachConnectorUsesPersistedEndpoints(useTCP: false)
}

@Test func attachConnectorUsesPersistedLoopbackEndpoints() async throws {
    try await assertAttachConnectorUsesPersistedEndpoints(useTCP: true)
}

private func assertAttachConnectorUsesPersistedEndpoints(useTCP: Bool) async throws {
    let fixture = try EndpointFixture(useTCP: useTCP)
    defer { fixture.close() }
    let paths = DevicePaths(root: fixture.directory, shortID: "fixture")
    let record = RuntimeRecord(pid: 1, qemu: "/fixture/qemu", startedAt: Date(timeIntervalSince1970: 0),
                               bluetoothPort: nil, shell: false, commandLine: "fixture", endpoints: fixture.endpoints,
                               launchID: UUID())
    let persistedEndpoints = record.endpoints(paths)
    let connections = await RuntimeEndpointConnector.connect(persistedEndpoints, qmpTimeout: 2,
                                                              consoleTimeout: 2, vncTimeout: 2)
    defer {
        connections.qmp?.close()
        connections.vnc?.close()
        connections.console?.close()
    }

    #expect(connections.qmp != nil)
    #expect(connections.vnc != nil)
    #expect(connections.console != nil)
    #expect(fixture.qmp.waitForProtocol())
    #expect(fixture.vnc.waitForProtocol())
    #expect(fixture.console.waitForAccept())
}
#endif
