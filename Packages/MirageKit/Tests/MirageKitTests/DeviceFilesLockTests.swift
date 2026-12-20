import Foundation
import Testing
@testable import MirageKit

#if canImport(Darwin)
import Darwin

private actor OfflineOperationGate {
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var started = false
    private var releaseRequested = false

    func markStarted() {
        started = true
        let continuations = startedContinuations
        startedContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedContinuations.append($0) }
    }

    func waitForRelease() async {
        if releaseRequested { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func release() {
        releaseRequested = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor EscapedOfflineFileSystem {
    private var value: OfflineGuestFileSystem?
    func store(_ fileSystem: OfflineGuestFileSystem) { value = fileSystem }
    func load() -> OfflineGuestFileSystem? { value }
}

private actor OfflineTaskHolder {
    private var task: Task<Bool, Never>?
    func store(_ task: Task<Bool, Never>) { self.task = task }
    func wait() async -> Bool { await task?.value ?? false }
}

private final class BlockingGuestFileSystem: GuestFileSystem, @unchecked Sendable {
    private let gate: OfflineOperationGate
    private let lock = NSLock()
    private var didBlock = false

    init(gate: OfflineOperationGate) { self.gate = gate }

    var isReadOnly: Bool { true }

    func list(_ path: String) async throws -> [GuestEntry] {
        let shouldBlock = lock.withLock {
            let shouldBlock = !didBlock
            didBlock = true
            return shouldBlock
        }
        if shouldBlock {
            await gate.markStarted()
            await gate.waitForRelease()
        }
        return []
    }

    func read(_ path: String, progress: (@Sendable (Double) -> Void)?) async throws -> Data {
        throw MirageError.invalid("Test filesystem is read-only")
    }
    func write(_ path: String, data: Data, progress: (@Sendable (Double) -> Void)?) async throws {
        throw MirageError.invalid("Test filesystem is read-only")
    }
    func createDirectory(_ path: String) async throws {
        throw MirageError.invalid("Test filesystem is read-only")
    }
    func remove(_ path: String) async throws {
        throw MirageError.invalid("Test filesystem is read-only")
    }
    func rename(_ path: String, to newPath: String) async throws {
        throw MirageError.invalid("Test filesystem is read-only")
    }
}

private struct DeviceFilesFixture {
    let root: URL
    let library: MirageLibrary
    let device: VirtualDevice
    let profile: DeviceProfile
    let nand: NANDSpec

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirage-device-files-lock-\(UUID().uuidString)", isDirectory: true)
        library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
        nand = NANDSpec(pageSize: 2048, oobSize: 16, pagesPerBlock: 4, blocks: 10,
                        resourceImage: "resource.bin", resourceFirstPage: 0, resourcePages: 4,
                        dataPages: 36, dataStartPage: 4)
        profile = DeviceProfile(
            id: "device-files-lock", name: "Device files lock", family: .watch,
            chip: "best1700", qemuBoard: "fixture", productPrefixes: ["miwear.watch.fixture"],
            screen: .init(width: 1, height: 1, shape: .roundedRect), buttons: [],
            storage: .init(mainNOR: false, nand: nand,
                           factory: .init(flash: .mainNOR, offset: 0, blockSize: 512,
                                          blockCount: 2, ioSize: 16, diskVersion: 0x00020000)),
            consoleUART: 0, defaults: .init(didPrefix: "1", psnPrefix: "T"), accent: "#000000")
        device = VirtualDevice(name: "Device files lock", profileID: profile.id,
                               firmwareID: "fixture-firmware",
                               identity: .init(did: "1", serial: "T",
                                               bluetoothAddress: "02:00:00:00:00:01"),
                               binding: .init(bound: false, authKey: "", userID: "", beaconKey: "",
                                              irKey: "", seqnum: ""),
                               options: .init(shell: false, bluetoothBridge: false))
        try library.saveProfile(profile)
        let lock = try DeviceLaunchLock.acquire(for: library.paths(for: device))
        defer { lock.release() }
        try library.saveDevice(device, whileHolding: lock)
        try makeNANDImage(at: library.paths(for: device).nand)
    }

    private func makeNANDImage(at url: URL) throws {
        var romfs = Data(repeating: 0, count: 320)
        romfs.replaceSubrange(0..<8, with: Data("-rom1fs-".utf8))
        romfs[10] = 1
        romfs[11] = 64
        romfs[35] = 1
        let stride = nand.pageSize + nand.oobSize
        var image = Data(repeating: 0xFF, count: nand.imageSize)
        for page in 0..<nand.resourcePages {
            let begin = page * nand.pageSize
            let end = min(romfs.count, begin + nand.pageSize)
            if begin < end {
                image.replaceSubrange(page * stride..<(page * stride + end - begin),
                                      with: romfs[begin..<end])
            }
        }
        try image.write(to: url)
    }

    func close() { try? FileManager.default.removeItem(at: root) }
}

@Suite(.serialized)
struct DeviceFilesLockTests {
@Test func deviceFilesOfflineMutationsSerializeWithStart() async throws {
    let fixture = try DeviceFilesFixture()
    defer { fixture.close() }

    let volumes = try DeviceFiles.offlineVolumes(library: fixture.library, deviceID: fixture.device.id)
    #expect(volumes.map(\.name).contains("resource"))
    let gate = OfflineOperationGate()
    let escaped = EscapedOfflineFileSystem()
    let operation = Task {
        try await DeviceFiles.withOfflineFileSystem(
            library: fixture.library, deviceID: fixture.device.id, volumeName: "resource") { fs in
                await escaped.store(fs)
                await gate.markStarted()
                await gate.waitForRelease()
                let entries = try await fs.list("/")
                #expect(entries.count == 1)
                #expect(entries[0].isDirectory)
            }
    }
    await gate.waitUntilStarted()

    let contention = Task.detached {
        do {
            let lock = try DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device))
            lock.release()
            return false
        } catch {
            return true
        }
    }
    #expect(await contention.value)
    await gate.release()
    try await operation.value

    let activeLock = try DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device))
    activeLock.release()
    let staleDisplayVolume = try #require(volumes.first(where: { $0.name == "resource" }))
    #expect(staleDisplayVolume.name == "resource")
    var changed = fixture.profile
    changed.storage.nand = nil
    try fixture.library.saveProfile(changed)
    var rejected = false
    do {
        try await DeviceFiles.withOfflineFileSystem(library: fixture.library,
                                                    deviceID: fixture.device.id,
                                                    volumeName: staleDisplayVolume.name) { _ in }
    } catch {
        rejected = true
    }
    #expect(rejected)
    if let escaped = await escaped.load() {
        do {
            _ = try await escaped.list("/")
            Issue.record("Offline filesystem remained usable outside its lock scope")
        } catch {
            #expect(error.localizedDescription.contains("scope has ended"))
        }
    } else {
        Issue.record("Offline filesystem scope was not captured by the test")
    }
}

@Test func offlineScopeDrainsInFlightOperationBeforeUnlock() async throws {
    let fixture = try DeviceFilesFixture()
    defer { fixture.close() }

    let operationGate = OfflineOperationGate()
    let callbackReturned = OfflineOperationGate()
    let fileSystem = BlockingGuestFileSystem(gate: operationGate)
    DeviceFiles.setTestingFileSystemFactory { _, _ in fileSystem }
    defer { DeviceFiles.setTestingFileSystemFactory(nil) }

    let escaped = EscapedOfflineFileSystem()
    let taskHolder = OfflineTaskHolder()
    let scope = Task {
        try await DeviceFiles.withOfflineFileSystem(
            library: fixture.library, deviceID: fixture.device.id, volumeName: "resource") { scoped in
                await escaped.store(scoped)
                let inFlight = Task<Bool, Never> { (try? await scoped.list("/")) != nil }
                await taskHolder.store(inFlight)
                await operationGate.waitUntilStarted()
                await callbackReturned.markStarted()
            }
    }
    await operationGate.waitUntilStarted()
    await callbackReturned.waitUntilStarted()

    let scoped = try #require(await escaped.load())
    var rejectedWhileClosing = false
    for _ in 0..<100 {
        do {
            _ = try await scoped.list("/")
            try await Task.sleep(for: .milliseconds(1))
        } catch {
            rejectedWhileClosing = true
            break
        }
    }
    #expect(rejectedWhileClosing)

    var lockAcquiredBeforeDrain = false
    for _ in 0..<50 {
        if let lock = try? DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device)) {
            lockAcquiredBeforeDrain = true
            lock.release()
            break
        }
        try await Task.sleep(for: .milliseconds(1))
    }

    await operationGate.release()
    try await scope.value
    #expect(await taskHolder.wait())
    #expect(!lockAcquiredBeforeDrain)

    var postScopeRejected = false
    do {
        _ = try await scoped.list("/")
    } catch {
        postScopeRejected = true
    }
    #expect(postScopeRejected)
    let reacquired = try DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device))
    reacquired.release()
}

@Test func offlineFilesystemMutationIsAtomicOnFailure() async throws {
    let fixture = try DeviceFilesFixture()
    defer { fixture.close() }

    let image = fixture.library.paths(for: fixture.device).nand
    let original = try Data(contentsOf: image)
    let offset = off_t(fixture.nand.dataFirstPage * (fixture.nand.pageSize + fixture.nand.oobSize))
    DeviceFiles.setTestingFileSystemFactory { volume, profile in
        guard let nand = profile.storage.nand, let pages = volume.nandPages else {
            throw MirageError.invalid("Test volume has no NAND layout")
        }
        let descriptor = Darwin.open(volume.image.path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { throw MirageError.io("Cannot open test NAND for update") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try YaffsVolume(handle: handle,
                              layout: .init(spec: nand, firstPage: pages.lowerBound, pages: pages.count),
                              writable: volume.writable)
    }
    defer { DeviceFiles.setTestingFileSystemFactory(nil) }

    DeviceFiles.setTestingOfflineMutationHook { stagedDescriptor in
        let descriptor: Int32
        let shouldClose: Bool
        if let stagedDescriptor {
            descriptor = stagedDescriptor
            shouldClose = false
        } else {
            descriptor = Darwin.open(image.path, O_RDONLY | O_CLOEXEC)
            shouldClose = true
        }
        guard descriptor >= 0 else { throw MirageError.io("Cannot inspect offline mutation image") }
        defer { if shouldClose { Darwin.close(descriptor) } }
        var byte: UInt8 = 0xFF
        guard pread(descriptor, &byte, 1, offset) == 1,
              byte != original[Int(offset)] else {
            throw MirageError.io("Offline mutation did not change the backing image")
        }
        throw MirageError.io("Injected offline mutation failure")
    }
    defer { DeviceFiles.setTestingOfflineMutationHook(nil) }

    var observedError: String?
    do {
        try await DeviceFiles.withOfflineFileSystem(library: fixture.library,
                                                    deviceID: fixture.device.id,
                                                    volumeName: "nand_data") { fileSystem in
            try await fileSystem.write("/rollback.bin", data: Data("partial-write".utf8))
        }
    } catch {
        observedError = error.localizedDescription
    }

    #expect(observedError?.contains("Injected offline mutation failure") == true,
            "Unexpected offline mutation error: \(observedError ?? "none")")
    #expect(try Data(contentsOf: image) == original)
}
}
#endif
