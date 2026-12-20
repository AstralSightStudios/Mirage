import Foundation
import Testing
@testable import Mirage
@testable import MirageKit

#if canImport(Darwin)
import Darwin

private func romFS(marker: UInt8) -> Data {
    var data = Data(repeating: marker, count: 512)
    data.replaceSubrange(0..<8, with: Data("-rom1fs-".utf8))
    data[8] = 0
    data[9] = 0
    data[10] = 2
    data[11] = 0
    data[16] = 0
    data.replaceSubrange(32..<304, with: Data(repeating: 0, count: 272))
    return data
}

@MainActor
private final class AppFixture {
    let root: URL
    let library: MirageLibrary
    let profile: DeviceProfile
    let firmware: Firmware
    private(set) var device: VirtualDevice

    init(board: String = "fixture", product: String = "miwear.watch.fixture",
         storage: StorageLayout? = nil) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirage-app-tests-\(UUID().uuidString)", isDirectory: true)
        library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
        profile = DeviceProfile(
            id: "app-test-\(UUID().uuidString.lowercased())", name: "App fixture", family: .watch,
            chip: "best1700", qemuBoard: board, productPrefixes: [product],
            screen: .init(width: 1, height: 1, shape: .roundedRect), buttons: [],
            storage: storage ?? .init(mainNOR: true,
                                      factory: .init(flash: .mainNOR, offset: 0, blockSize: 4096,
                                                     blockCount: 4, ioSize: 16, diskVersion: 0x00020000)),
            consoleUART: 0, defaults: .init(didPrefix: "1", psnPrefix: "T"), accent: "#000000")
        firmware = Firmware(id: "app-test-fw-\(UUID().uuidString.lowercased())", product: product,
                            version: "1", chip: "best1700", buildDate: nil, customerVersion: nil,
                            importedAt: Date(timeIntervalSince1970: 0), source: .imported(path: "/fixture"),
                            images: [:], releaseNotes: nil)
        device = VirtualDevice(name: "App fixture", profileID: profile.id, firmwareID: firmware.id,
                               identity: .init(did: "1", serial: "APPTEST",
                                               bluetoothAddress: "02:00:00:00:00:01"),
                               binding: .init(bound: false, authKey: "", userID: "", beaconKey: "",
                                              irKey: "", seqnum: ""),
                               options: .init(shell: false, bluetoothBridge: false))
        try library.saveProfile(profile)
        try FileManager.default.createDirectory(at: library.firmwareDirectory(firmware.id),
                                                withIntermediateDirectories: true)
        try library.saveFirmware(firmware)
        let launchLock = try DeviceLaunchLock.acquire(for: library.paths(for: device))
        defer { launchLock.release() }
        try library.saveDevice(device, whileHolding: launchLock)

        if let nand = profile.storage.nand {
            var image = Data(repeating: 0xFF, count: nand.imageSize)
            let resource = romFS(marker: 0x27)
            image.replaceSubrange(0..<resource.count, with: resource)
            try image.write(to: library.paths(for: device).nand)
        }
    }

    func createFactoryImage() throws -> [FactoryIdentity.Property] {
        let properties = ImageBuilder.factoryProperties(identity: device.identity, binding: device.binding)
        let paths = library.paths(for: device)
        try ImageBuilder.createErasedNOR(at: paths.nor, size: 16_384)
        try ImageBuilder.writeFactory(into: paths.nor, part: profile.storage.factory, properties: properties)
        device.storage.builtAt = Date(timeIntervalSince1970: 1)
        device.storage.contentFirmwareID = firmware.id
        device.storage.factoryProperties = properties
        let launchLock = try DeviceLaunchLock.acquire(for: paths)
        defer { launchLock.release() }
        try library.saveDevice(device, whileHolding: launchLock)
        return properties
    }

    var deviceMetadataURL: URL { library.paths(for: device).root.appendingPathComponent("device.json") }
    var profileMetadataURL: URL { library.profilesDirectory.appendingPathComponent("\(profile.id).json") }

    func close() { try? FileManager.default.removeItem(at: root) }
}

private actor OfflineOperationBarrier {
    private var armedOperation: String?
    private var paused = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func arm(_ operation: String) {
        armedOperation = operation
        paused = false
        releaseContinuation = nil
    }

    func pauseIfArmed(_ operation: String) async {
        guard armedOperation == operation else { return }
        armedOperation = nil
        paused = true
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilPaused() async -> Bool {
        for _ in 0..<500 {
            if paused { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return paused
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor MemoryGuestTree {
    private var files: [String: Data] = ["/resource.rom": romFS(marker: 0x31), "/hello.txt": Data("hello".utf8)]
    private var directories: Set<String> = ["/"]

    func list(_ path: String) throws -> [GuestEntry] {
        guard directories.contains(path) else { throw MirageError.notFound(path) }
        let dirs = directories.filter { $0 != path && GuestPath.parent($0) == path }.map {
            GuestEntry(name: GuestPath.name($0), path: $0, isDirectory: true, size: 0)
        }
        let files = files.compactMap { key, value -> GuestEntry? in
            guard GuestPath.parent(key) == path else { return nil }
            return GuestEntry(name: GuestPath.name(key), path: key, isDirectory: false,
                              size: Int64(value.count))
        }
        return dirs + files
    }

    func read(_ path: String) throws -> Data {
        guard let data = files[path] else { throw MirageError.notFound(path) }
        return data
    }

    func write(_ path: String, data: Data) throws {
        guard directories.contains(GuestPath.parent(path)) else { throw MirageError.notFound(path) }
        files[path] = data
    }

    func createDirectory(_ path: String) throws {
        guard directories.contains(GuestPath.parent(path)) else { throw MirageError.notFound(path) }
        directories.insert(path)
    }

    func remove(_ path: String) throws {
        guard files.removeValue(forKey: path) != nil || directories.remove(path) != nil else {
            throw MirageError.notFound(path)
        }
    }

    func rename(_ path: String, to newPath: String) throws {
        guard let data = files.removeValue(forKey: path) else { throw MirageError.notFound(path) }
        files[newPath] = data
    }
}

private actor BarrierGuestFileSystem: GuestFileSystem {
    nonisolated let isReadOnly = false
    private let tree: MemoryGuestTree
    private let barrier: OfflineOperationBarrier

    init(tree: MemoryGuestTree, barrier: OfflineOperationBarrier) {
        self.tree = tree
        self.barrier = barrier
    }

    func list(_ path: String) async throws -> [GuestEntry] {
        await barrier.pauseIfArmed("list")
        return try await tree.list(path)
    }
    func read(_ path: String, progress: (@Sendable (Double) -> Void)?) async throws -> Data {
        await barrier.pauseIfArmed("read")
        progress?(1)
        return try await tree.read(path)
    }
    func write(_ path: String, data: Data, progress: (@Sendable (Double) -> Void)?) async throws {
        await barrier.pauseIfArmed("write")
        try await tree.write(path, data: data)
        progress?(1)
    }
    func createDirectory(_ path: String) async throws {
        await barrier.pauseIfArmed("createDirectory")
        try await tree.createDirectory(path)
    }
    func remove(_ path: String) async throws {
        await barrier.pauseIfArmed("remove")
        try await tree.remove(path)
    }
    func rename(_ path: String, to newPath: String) async throws {
        await barrier.pauseIfArmed("rename")
        try await tree.rename(path, to: newPath)
    }
}

private final class ReplacementBarrier: @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let releaseGate = DispatchSemaphore(value: 0)
    func pause() { started.signal(); releaseGate.wait() }
    func waitUntilPaused() async -> Bool {
        for _ in 0..<500 {
            if started.wait(timeout: .now()) == .success { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }
    func release() { releaseGate.signal() }
}

private final class InspectionReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() { lock.withLock { stored += 1 } }
    func reset() { lock.withLock { stored = 0 } }
    var value: Int { lock.withLock { stored } }
}

@MainActor
private func assertOfflineLocksHold(_ fixture: AppFixture, replacement: URL) async {
    let deviceBefore = (try? Data(contentsOf: fixture.deviceMetadataURL))
    let profileBefore = (try? Data(contentsOf: fixture.profileMetadataURL))
    let imageURL = fixture.library.paths(for: fixture.device).nand
    let imageBefore = (try? Data(contentsOf: imageURL))

    let session = DeviceSession(deviceID: fixture.device.id, library: fixture.library)
    var startBlocked = false
    do {
        try await session.start(qemu: URL(fileURLWithPath: "/usr/bin/false"))
    } catch {
        startBlocked = error.localizedDescription.contains("acquire launch lock")
    }
    #expect(startBlocked)

    var changedProfile = fixture.profile
    changedProfile.name = "must not be saved while offline access is active"
    var profileBlocked = false
    do { try fixture.library.saveProfile(changedProfile) }
    catch { profileBlocked = true }
    #expect(profileBlocked)

    var replacementBlocked = false
    do {
        try DeviceFiles.replaceOfflineImage(library: fixture.library, deviceID: fixture.device.id,
                                            volumeName: "resource", with: replacement)
    } catch { replacementBlocked = true }
    #expect(replacementBlocked)
    #expect((try? Data(contentsOf: fixture.deviceMetadataURL)) == deviceBefore)
    #expect((try? Data(contentsOf: fixture.profileMetadataURL)) == profileBefore)
    #expect((try? Data(contentsOf: imageURL)) == imageBefore)
}

@MainActor
@Test func testBootRejectsQ64GLWithoutEvidenceBeforeSpawn() async throws {
    let fixture = try AppFixture(board: "q64gl", product: "miwear.watch.q64gl")
    defer { fixture.close() }
    let metadata = try Data(contentsOf: fixture.deviceMetadataURL)
    let model = AppModel(library: fixture.library, attachRunning: false)

    model.boot(fixture.device.id)

    #expect(model.alert?.title == "Evidence required")
    #expect(model.alert?.message.contains("hardware and storage evidence") == true)
    #expect(model.state(of: fixture.device.id) == .stopped)
    #expect(model.sessions[fixture.device.id] == nil)
    #expect(try Data(contentsOf: fixture.deviceMetadataURL) == metadata)
    #expect(!FileManager.default.fileExists(atPath: fixture.library.paths(for: fixture.device).runtimeFile.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.library.paths(for: fixture.device).pidFile.path))
}

@MainActor
@Test func testFileBrowserOfflineOperationsHoldLocksAndReResolveVolume() async throws {
    let nand = NANDSpec(pageSize: 2048, oobSize: 16, pagesPerBlock: 4, blocks: 64,
                        resourceImage: "resource.rom", resourceFirstPage: 0, resourcePages: 4,
                        dataPages: 252, dataStartPage: 4)
    let storage = StorageLayout(mainNOR: false, nand: nand,
                                factory: .init(flash: .mainNOR, offset: 0, blockSize: 512,
                                               blockCount: 2, ioSize: 16, diskVersion: 0x00020000))
    let fixture = try AppFixture(storage: storage)
    defer { fixture.close() }
    let sourceImage = fixture.root.appendingPathComponent("replacement.rom")
    try romFS(marker: 0x7A).write(to: sourceImage)
    let gate = OfflineOperationBarrier()
    let tree = MemoryGuestTree()
    DeviceFiles.setTestingFileSystemFactory { _, _ in BarrierGuestFileSystem(tree: tree, barrier: gate) }
    defer { DeviceFiles.setTestingFileSystemFactory(nil) }

    let model = AppModel(library: fixture.library, attachRunning: false)
    let browser = FileBrowser(deviceID: fixture.device.id, model: model)
    await browser.reloadSources()
    let dataVolume = try #require(browser.volumes.first(where: { $0.name == "nand_data" }))
    let resourceVolume = try #require(browser.volumes.first(where: { $0.name == "resource" }))
    #expect(browser.source == .volume(dataVolume))

    let pausedGate = gate
    func paused(_ operation: String, _ action: @escaping () async -> Void) async {
        await pausedGate.arm(operation)
        let work = Task { await action() }
        let didPause = await pausedGate.waitUntilPaused()
        #expect(didPause, "FileBrowser did not reach the \(operation) barrier")
        if didPause { await assertOfflineLocksHold(fixture, replacement: sourceImage) }
        await pausedGate.release()
        await work.value
    }

    await paused("list") { await browser.refresh() }
    let hello = GuestEntry(name: "hello.txt", path: "/hello.txt", isDirectory: false, size: 5)
    var openedURL: URL?
    browser.openFile = { openedURL = $0 }
    await paused("read") { await browser.open(hello) }
    #expect(openedURL.flatMap { try? Data(contentsOf: $0) } == Data("hello".utf8))

    let romEntry = GuestEntry(name: "resource.rom", path: "/resource.rom", isDirectory: false, size: 512)
    await paused("read") { await browser.browseImage(romEntry) }
    #expect(browser.source == .image("resource.rom"))
    await browser.select(.volume(dataVolume))
    #expect(browser.source == .volume(dataVolume))

    // Mutations run against a staged copy of the real YAFFS image. The DEBUG
    // hook fires before publication while the device/profile locks are held.
    DeviceFiles.setTestingFileSystemFactory(nil)
    let mutationBarrier = ReplacementBarrier()
    DeviceFiles.setTestingOfflineMutationHook { _ in mutationBarrier.pause() }
    defer { DeviceFiles.setTestingOfflineMutationHook(nil) }

    func pausedMutation(_ operation: String, _ action: @escaping () async -> Void) async {
        let work = Task { await action() }
        let didPause = await mutationBarrier.waitUntilPaused()
        #expect(didPause, "FileBrowser did not reach the \(operation) mutation barrier")
        if didPause { await assertOfflineLocksHold(fixture, replacement: sourceImage) }
        mutationBarrier.release()
        await work.value
        if let alert = model.alert {
            Issue.record("Unexpected alert after \(operation): \(alert.title): \(alert.message)")
        }
    }

    let upload = fixture.root.appendingPathComponent("upload.txt")
    try Data("uploaded".utf8).write(to: upload)
    #expect(browser.canWrite)
    await pausedMutation("write") { await browser.upload([upload]) }
    let downloaded = fixture.root.appendingPathComponent("downloaded", isDirectory: true)
    try FileManager.default.createDirectory(at: downloaded, withIntermediateDirectories: true)
    await browser.download([GuestEntry(name: "upload.txt", path: "/upload.txt",
                                       isDirectory: false, size: 8)], to: downloaded)
    #expect(try Data(contentsOf: downloaded.appendingPathComponent("upload.txt")) == Data("uploaded".utf8))
    let saved = fixture.root.appendingPathComponent("saved.txt")
    await browser.save(GuestEntry(name: "upload.txt", path: "/upload.txt",
                                  isDirectory: false, size: 8), as: saved)
    #expect(try Data(contentsOf: saved) == Data("uploaded".utf8))
    await pausedMutation("createDirectory") { await browser.createFolder("new-folder") }
    await pausedMutation("rename") {
        await browser.rename(GuestEntry(name: "upload.txt", path: "/upload.txt",
                                        isDirectory: false, size: 8), to: "renamed.txt")
    }
    await pausedMutation("remove") {
        await browser.delete([GuestEntry(name: "renamed.txt", path: "/renamed.txt",
                                         isDirectory: false, size: 8)])
    }

    await browser.select(.volume(resourceVolume))
    let replacementGate = ReplacementBarrier()
    DeviceFiles.setTestingImageReplacementHook { replacementGate.pause() }
    let replaceWork = Task { await browser.replaceImage(with: sourceImage) }
    let replacementPaused = await replacementGate.waitUntilPaused()
    #expect(replacementPaused)
    if replacementPaused { await assertOfflineLocksHold(fixture, replacement: sourceImage) }
    replacementGate.release()
    await replaceWork.value
    DeviceFiles.setTestingImageReplacementHook(nil)
    let replacedBytes = try Data(contentsOf: fixture.library.paths(for: fixture.device).nand)
    #expect(replacedBytes != Data(repeating: 0xFF, count: replacedBytes.count))

    var changedProfile = fixture.profile
    changedProfile.storage.nand = nil
    try fixture.library.saveProfile(changedProfile)
    await browser.refresh()
    #expect(model.alert?.message.contains("no longer exists") == true)
    #expect(browser.volumes.contains(where: { $0 == resourceVolume }))
    #expect(try Data(contentsOf: fixture.library.paths(for: fixture.device).nand) == replacedBytes)
}

@MainActor
@Test func testInspectorUsesLockedStorageSnapshot() async throws {
    let fixture = try AppFixture()
    defer { fixture.close() }
    let properties = try fixture.createFactoryImage()
    let model = AppModel(library: fixture.library, attachRunning: false)
    let counter = InspectionReadCounter()
    DeviceStorage.setInspectionImageReadObserverForTesting { _ in counter.increment() }
    defer { DeviceStorage.setInspectionImageReadObserverForTesting(nil) }

    await model.loadStorageInspection(for: fixture.device.id)
    guard case .loaded(let snapshot)? = model.storageInspectionState(for: fixture.device.id) else {
        Issue.record("Expected a loaded storage snapshot")
        return
    }
    #expect(snapshot.factoryProperties == properties)
    #expect(snapshot.images.map(\.role) == [.mainNOR])
    #expect(Set(Mirror(reflecting: snapshot).children.compactMap(\.label)) ==
            Set(["device", "profile", "images", "factoryProperties", "factoryError", "partitions", "partitionsError"]))
    #expect(counter.value > 0)

    let paths = fixture.library.paths(for: fixture.device)
    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: true)
    let endpoints = DeviceEndpoints(qmp: .tcp(6201), qmpAux: .tcp(6202), vnc: .tcp(5900),
                                    console: .tcp(6204), gdb: .tcp(6205))
    try RuntimeRecord(pid: getpid(), qemu: "/fixture/qemu", startedAt: Date(), bluetoothPort: nil,
                      shell: false, commandLine: "fixture", endpoints: endpoints, launchID: UUID())
        .write(to: paths.runtimeFile)
    counter.reset()
    await model.loadStorageInspection(for: fixture.device.id)
    guard case .unavailable(let activeMessage)? = model.storageInspectionState(for: fixture.device.id) else {
        Issue.record("A live owner must make storage inspection unavailable")
        return
    }
    #expect(activeMessage.contains("live runtime owner"))
    #expect(counter.value == 0)

    try Data("{ malformed runtime owner".utf8).write(to: paths.runtimeFile, options: .atomic)
    counter.reset()
    await model.loadStorageInspection(for: fixture.device.id)
    guard case .unavailable? = model.storageInspectionState(for: fixture.device.id) else {
        Issue.record("A malformed owner must make storage inspection unavailable")
        return
    }
    #expect(counter.value == 0)

    let lock = try DeviceLaunchLock.acquire(for: paths)
    counter.reset()
    await model.loadStorageInspection(for: fixture.device.id)
    lock.release()
    guard case .unavailable(let lockMessage)? = model.storageInspectionState(for: fixture.device.id) else {
        Issue.record("Device-lock contention must make storage inspection unavailable")
        return
    }
    #expect(!lockMessage.isEmpty)
    #expect(counter.value == 0)
}
#endif
