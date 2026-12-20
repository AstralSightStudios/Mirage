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
        lock.lock()
        let listeningSocket = listener
        lock.unlock()
        DispatchQueue.global().async { [self] in
            let acceptedClient = Darwin.accept(listeningSocket, nil, nil)
            guard acceptedClient >= 0 else { return }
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
    }

    func waitForAccept() -> Bool {
        accepted.wait(timeout: .now() + 3) == .success
    }

    func waitForProtocol() -> Bool {
        completed.wait(timeout: .now() + 3) == .success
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

private struct FixtureSocketError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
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
}

@Test func launchPlanArgumentsAndRuntimeRecordPreserveInjectedEndpoints() throws {
    let fixture = try LaunchFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    let endpointSets = [
        DeviceEndpoints(qmp: .unix("/run/test/qmp.sock"), qmpAux: .unix("/run/test/qmp-aux.sock"),
                        vnc: .unix("/run/test/vnc.sock"), console: .unix("/run/test/console.sock"),
                        gdb: .unix("/run/test/gdb.sock")),
        DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5907),
                        console: .tcp(6103), gdb: .tcp(6104)),
    ]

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
                                   bluetoothPort: nil, shell: false, commandLine: "fixture", endpoints: endpoints)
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
                               bluetoothPort: nil, shell: false, commandLine: "fixture", endpoints: fixture.endpoints)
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
