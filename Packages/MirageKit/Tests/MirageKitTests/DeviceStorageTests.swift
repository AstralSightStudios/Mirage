import Foundation
import Testing
@testable import MirageKit

#if canImport(Darwin)
import Darwin

private struct VerificationFixture {
    let root: URL
    let library: MirageLibrary
    let device: VirtualDevice
    let profile: DeviceProfile
    let factoryProperties: [FactoryIdentity.Property]

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirage-storage-verify-\(UUID().uuidString)", isDirectory: true)
        library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
        profile = DeviceProfile(
            id: "verify-profile", name: "Verify", family: .watch, chip: "best1700", qemuBoard: "fixture",
            productPrefixes: ["miwear.watch.fixture"],
            screen: .init(width: 1, height: 1, shape: .roundedRect), buttons: [],
            storage: .init(mainNOR: true, sensorNORSize: 4096,
                           factory: .init(flash: .mainNOR, offset: 0, blockSize: 2048,
                                          blockCount: 4, ioSize: 16, diskVersion: 0x00020000)),
            consoleUART: 0, defaults: .init(didPrefix: "1", psnPrefix: "T"), accent: "#000000")
        device = VirtualDevice(name: "Verify", profileID: profile.id, firmwareID: "fixture-firmware",
                               identity: .init(did: "1", serial: "T", bluetoothAddress: "02:00:00:00:00:01"),
                               binding: .init(bound: false, authKey: "", userID: "", beaconKey: "",
                                              irKey: "", seqnum: ""),
                               options: .init(shell: false, bluetoothBridge: false))
        factoryProperties = [.init(key: "ro.factory.did", value: "1"),
                             .init(key: "ro.factory.psn", value: "T"),
                             .init(key: "ro.factory.mac_bt", value: "02:00:00:00:00:01")]
        try library.saveProfile(profile)
        let lock = try DeviceLaunchLock.acquire(for: library.paths(for: device))
        defer { lock.release() }
        try library.saveDevice(device, whileHolding: lock)
    }

    func requirements() -> DeviceStorage.VerificationRequirements {
        DeviceStorage.VerificationRequirements(
            expectedProfile: profile,
            imageByteCounts: [.mainNOR: 16384, .sensorNOR: 4096],
            contentFirmwareID: device.firmwareID,
            factoryProperties: factoryProperties,
            library: library,
            deviceID: device.id)
    }

    func close() { try? FileManager.default.removeItem(at: root) }
}

private func rejectedVerification<T>(_ body: () throws -> T) -> Bool {
    do {
        _ = try body()
        return false
    } catch {
        return true
    }
}

private func rejectedInspection<T>(_ body: () async throws -> T) async -> Bool {
    do {
        _ = try await body()
        return false
    } catch {
        return true
    }
}

@Test func verifyExistingImagesAllowsOnlyPristineAllMissingOrExactMatch() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }
    let storage = DeviceStorage(library: fixture.library)
    let requirements = fixture.requirements()

    #expect(try storage.verifyExistingImages(of: context.device, currentProfile: context.profile,
                                               requirements: requirements,
                                               whileHoldingDevice: context.deviceLock,
                                               whileHoldingProfile: context.profileLock) == .allMissing)

    let paths = fixture.library.paths(for: context.device)
    try ImageBuilder.createErasedNOR(at: paths.nor, size: 16384)
    try ImageBuilder.writeFactory(into: paths.nor, part: context.profile.storage.factory,
                                  properties: fixture.factoryProperties)
    try ImageBuilder.createErasedNOR(at: paths.sensorNOR, size: 4096)
    var verified = context.device
    verified.storage.builtAt = Date(timeIntervalSince1970: 1)
    verified.storage.contentFirmwareID = fixture.device.firmwareID
    verified.storage.factoryProperties = fixture.factoryProperties
    try fixture.library.saveDevice(verified, whileHolding: context.deviceLock)

    #expect(try storage.verifyExistingImages(of: verified, currentProfile: context.profile,
                                               requirements: requirements,
                                               whileHoldingDevice: context.deviceLock,
                                               whileHoldingProfile: context.profileLock) == .verified)

    try FileManager.default.removeItem(at: paths.sensorNOR)
    #expect(rejectedVerification {
        try storage.verifyExistingImages(of: verified, currentProfile: context.profile,
                                         requirements: requirements,
                                         whileHoldingDevice: context.deviceLock,
                                         whileHoldingProfile: context.profileLock)
    })
    try ImageBuilder.createErasedNOR(at: paths.sensorNOR, size: 4095)
    #expect(rejectedVerification {
        try storage.verifyExistingImages(of: verified, currentProfile: context.profile,
                                         requirements: requirements,
                                         whileHoldingDevice: context.deviceLock,
                                         whileHoldingProfile: context.profileLock)
    })
    try ImageBuilder.createErasedNOR(at: paths.sensorNOR, size: 4096)
    var staleProfile = context.profile
    staleProfile.qemuBoard = "different"
    #expect(rejectedVerification {
        try storage.verifyExistingImages(of: verified, currentProfile: staleProfile,
                                         requirements: requirements,
                                         whileHoldingDevice: context.deviceLock,
                                         whileHoldingProfile: context.profileLock)
    })
}

@Test func offlineInspectionUsesDeviceAndProfileLocksAndRejectsActiveOwner() async throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    try ImageBuilder.createErasedNOR(at: paths.nor, size: 16384)
    try ImageBuilder.writeFactory(into: paths.nor, part: fixture.profile.storage.factory,
                                  properties: fixture.factoryProperties)
    try ImageBuilder.createErasedNOR(at: paths.sensorNOR, size: 4096)

    let snapshot = try await DeviceStorage(library: fixture.library).inspectOffline(deviceID: fixture.device.id)
    #expect(snapshot.device.id == fixture.device.id)
    #expect(snapshot.profile.id == fixture.profile.id)
    #expect(snapshot.images.map(\.role).sorted { $0.rawValue < $1.rawValue } == [.mainNOR, .sensorNOR])
    #expect(snapshot.images.allSatisfy { $0.exists && $0.size > 0 && $0.allocated >= 0 })
    #expect(snapshot.factoryProperties == fixture.factoryProperties)
    #expect(snapshot.partitions.isEmpty)

    try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: true)
    let endpoints = DeviceEndpoints(qmp: .tcp(6101), qmpAux: .tcp(6102), vnc: .tcp(5900),
                                    console: .tcp(6103), gdb: .tcp(6104))
    let active = RuntimeRecord(pid: getpid(), qemu: "/fixture/qemu", startedAt: Date(),
                               bluetoothPort: nil, shell: false, commandLine: "fixture",
                               endpoints: endpoints, launchID: UUID())
    try active.write(to: paths.runtimeFile)
    #expect(await rejectedInspection {
        try await DeviceStorage(library: fixture.library).inspectOffline(deviceID: fixture.device.id)
    })
}

@Test func provisionIfMissingRequiresAllImagesMissingAndPristineState() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("mirage-provision-if-missing-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
    let profile = DeviceProfile(
        id: "provision-if-missing", name: "Provision fixture", family: .watch,
        chip: "best1700", qemuBoard: "fixture", productPrefixes: ["miwear.watch.fixture"],
        screen: .init(width: 1, height: 1, shape: .roundedRect), buttons: [],
        storage: .init(mainNOR: false, sensorNORSize: 16384,
                       factory: .init(flash: .sensorNOR, offset: 0, blockSize: 4096,
                                      blockCount: 4, ioSize: 16, diskVersion: 0x00020000)),
        consoleUART: 0, defaults: .init(didPrefix: "1", psnPrefix: "T"), accent: "#000000")
    let firmware = Firmware(id: "provision-firmware", product: "miwear.watch.fixture", version: "1",
                            chip: "best1700", buildDate: nil, customerVersion: nil,
                            importedAt: Date(timeIntervalSince1970: 0), source: .imported(path: "/fixture"),
                            images: [:], releaseNotes: nil)
    var device = VirtualDevice(name: "Provision fixture", profileID: profile.id, firmwareID: firmware.id,
                               identity: .init(did: "1", serial: "T", bluetoothAddress: "02:00:00:00:00:01"),
                               binding: .init(bound: false, authKey: "", userID: "", beaconKey: "",
                                              irKey: "", seqnum: ""),
                               options: .init(shell: false, bluetoothBridge: false))
    try library.saveProfile(profile)
    try FileManager.default.createDirectory(at: library.firmwareDirectory(firmware.id),
                                            withIntermediateDirectories: true)
    try library.saveFirmware(firmware)
    let deviceLock = try DeviceLaunchLock.acquire(for: library.paths(for: device))
    try library.saveDevice(device, whileHolding: deviceLock)
    deviceLock.release()

    let storage = DeviceStorage(library: library)
    try await storage.provisionIfMissing(&device, expectedImageByteCounts: [.sensorNOR: 16384])
    let paths = library.paths(for: device)
    let imageBytes = try Data(contentsOf: paths.sensorNOR)
    let metadataBytes = try Data(contentsOf: paths.root.appendingPathComponent("device.json"))
    #expect(imageBytes.count == 16384)
    #expect(device.storage.builtAt != nil)
    #expect(try storage.readFactory(of: device) == device.storage.factoryProperties)

    var secondAttempt = library.device(device.id)!
    var rejectedExistingImage = false
    do {
        try await storage.provisionIfMissing(&secondAttempt,
                                             expectedImageByteCounts: [.sensorNOR: 16384])
    } catch { rejectedExistingImage = true }
    #expect(rejectedExistingImage)
    #expect(try Data(contentsOf: paths.sensorNOR) == imageBytes)
    #expect(try Data(contentsOf: paths.root.appendingPathComponent("device.json")) == metadataBytes)
}

@Test func offlineImageRevealRunsWhileDeviceAndProfileLocksAreHeld() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    let image = Data("managed NOR image".utf8)
    try image.write(to: paths.nor)
    let storage = DeviceStorage(library: fixture.library)

    let callbackResult = try storage.withOfflineImageURLForReveal(
        deviceID: fixture.device.id, role: .mainNOR
    ) { url in
        #expect(url == paths.nor)
        #expect((try? Data(contentsOf: url)) == image)
        var deviceLockBlocked = false
        do {
            let lock = try DeviceLaunchLock.acquire(for: paths)
            lock.release()
        } catch {
            deviceLockBlocked = true
        }
        #expect(deviceLockBlocked)
        var changed = fixture.profile
        changed.name = "must not save during reveal"
        var profileBlocked = false
        do { try fixture.library.saveProfile(changed) } catch { profileBlocked = true }
        #expect(profileBlocked)
        return "revealed"
    }
    #expect(callbackResult == "revealed")

    let activeLock = try DeviceLaunchLock.acquire(for: paths)
    activeLock.release()
}

@Test func duplicateUsesOrderedSourceAndDestinationLocks() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let storage = DeviceStorage(library: fixture.library)
    let sameIDRejected: Bool
    do {
        _ = try storage.duplicate(fixture.device, name: "invalid copy", destinationID: fixture.device.id)
        sameIDRejected = false
    } catch {
        sameIDRejected = true
    }
    #expect(sameIDRejected)
    let reacquired = try DeviceLaunchLock.acquire(for: fixture.library.paths(for: fixture.device))
    reacquired.release()

    let sourcePaths = fixture.library.paths(for: fixture.device)
    try ImageBuilder.createErasedNOR(at: sourcePaths.nor, size: 16384)
    try ImageBuilder.writeFactory(into: sourcePaths.nor, part: fixture.profile.storage.factory,
                                  properties: fixture.factoryProperties)

    let destinationID = UUID()
    let copy = try storage.duplicate(fixture.device, name: "ordered copy", destinationID: destinationID)
    #expect(copy.id == destinationID)
    #expect(fixture.library.device(destinationID)?.name == "ordered copy")
    let copiedNOR = fixture.library.paths(for: copy).nor
    #expect(try Data(contentsOf: copiedNOR).count == 16384)
    #expect(try storage.readFactory(of: copy) == ImageBuilder.factoryProperties(
        identity: copy.identity, binding: copy.binding))
}

private struct InjectedImageWriteFailure: Error, Sendable {}

@Test func managedImageTransactionPreservesOriginalOnWriteFailure() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }
    let url = fixture.library.paths(for: context.device).nor
    let original = Data("original managed image bytes".utf8)
    try original.write(to: url)
    var originalInfo = stat()
    #expect(lstat(url.path, &originalInfo) == 0)

    var rejected = false
    do {
        try ManagedImageTransaction.update(library: fixture.library, device: context.device,
                                           role: .mainNOR, whileHoldingDevice: context.deviceLock,
                                           whileHoldingProfile: context.profileLock) { descriptor in
            try ManagedImageTransaction.writeAll(descriptor, data: Data("partial staged write".utf8), offset: 0)
            throw InjectedImageWriteFailure()
        }
    } catch {
        rejected = true
    }

    var afterInfo = stat()
    #expect(rejected)
    #expect(try Data(contentsOf: url) == original)
    #expect(lstat(url.path, &afterInfo) == 0)
    #expect(afterInfo.st_dev == originalInfo.st_dev && afterInfo.st_ino == originalInfo.st_ino)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    #expect(!remaining.contains(where: { $0.contains(".stage-") }))
}

@Test func managedImageTransactionRejectsPathReplacement() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }
    let paths = fixture.library.paths(for: context.device)
    let url = paths.nor
    let original = Data("original managed image bytes".utf8)
    let replacement = Data("replacement target must not be followed".utf8)
    try original.write(to: url)
    let movedOriginal = fixture.root.appendingPathComponent("moved-original.img")
    let replacementTarget = fixture.root.appendingPathComponent("replacement-target.img")
    try replacement.write(to: replacementTarget)

    var refusedReplacement = false
    do {
        try ManagedImageTransaction.update(library: fixture.library, device: context.device,
                                           role: .mainNOR, whileHoldingDevice: context.deviceLock,
                                           whileHoldingProfile: context.profileLock) { descriptor in
            try ManagedImageTransaction.writeAll(descriptor, data: Data("staged bytes".utf8), offset: 0)
            try FileManager.default.moveItem(at: url, to: movedOriginal)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: replacementTarget)
        }
    } catch {
        refusedReplacement = true
    }
    #expect(refusedReplacement)
    #expect(try Data(contentsOf: movedOriginal) == original)
    #expect(try Data(contentsOf: replacementTarget) == replacement)
    var replacementInfo = stat()
    #expect(lstat(url.path, &replacementInfo) == 0)
    #expect((replacementInfo.st_mode & S_IFMT) == S_IFLNK)

    try FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    var refusedDirectory = false
    do {
        try ManagedImageTransaction.update(library: fixture.library, device: context.device,
                                           role: .mainNOR, whileHoldingDevice: context.deviceLock,
                                           whileHoldingProfile: context.profileLock) { _ in }
    } catch {
        refusedDirectory = true
    }
    #expect(refusedDirectory, "A directory at an image path must never be treated as a managed image")
}

@Test func managedImageTransactionPublishesCompleteVerifiedStage() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }
    let url = fixture.library.paths(for: context.device).nor
    let complete = Data("complete staged image".utf8)
    var stagedInfo = stat()

    try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                       role: .mainNOR, expectedSize: Int64(complete.count),
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ManagedImageTransaction.writeAll(descriptor, data: complete, offset: 0)
        #expect(fstat(descriptor, &stagedInfo) == 0)
    }
    var publishedInfo = stat()
    #expect(lstat(url.path, &publishedInfo) == 0)
    #expect(stagedInfo.st_dev == publishedInfo.st_dev && stagedInfo.st_ino == publishedInfo.st_ino)
    #expect(try Data(contentsOf: url) == complete)

    var collisionRejected = false
    do {
        try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                           role: .mainNOR, expectedSize: Int64(complete.count),
                                           whileHoldingDevice: context.deviceLock,
                                           whileHoldingProfile: context.profileLock) { _ in
            #expect(Bool(false), "An existing destination must not reach the writer")
        }
    } catch {
        collisionRejected = true
    }
    #expect(collisionRejected)
    #expect(try Data(contentsOf: url) == complete)
}

@Test func managedImageDescriptorNORFactoryRoundTrip() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }
    let size = 16384
    try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                       role: .mainNOR, expectedSize: Int64(size),
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.createErasedNOR(to: descriptor, size: size)
        try ImageBuilder.writeFactory(into: descriptor, imageSize: Int64(size),
                                      part: context.profile.storage.factory,
                                      properties: fixture.factoryProperties)
    }
    let properties = try ManagedImageTransaction.withRead(
        library: fixture.library, device: context.device, role: .mainNOR,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
    ) { descriptor, imageSize in
        #expect(imageSize == Int64(size))
        var prefix = Data(count: 32)
        let read = prefix.withUnsafeMutableBytes { buffer in
            let offset = context.profile.storage.factory.offset + context.profile.storage.factory.size + 32
            return pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
        }
        #expect(read == prefix.count)
        #expect(prefix == Data(repeating: 0xFF, count: prefix.count))
        return try ImageBuilder.readFactory(from: descriptor, part: context.profile.storage.factory)
    }
    #expect(properties == fixture.factoryProperties)
}

@Test func managedNANDDescriptorBuildAndUpdateMatchesPathBuilder() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let spec = NANDSpec(pageSize: 512, oobSize: 16, pagesPerBlock: 4, blocks: 4,
                        resourceImage: "resource.bin", resourceFirstPage: 2, resourcePages: 3)
    var profile = fixture.profile
    profile.storage.nand = spec
    try fixture.library.saveProfile(profile)
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }

    let resource = fixture.root.appendingPathComponent("resource.bin")
    let updatedResource = fixture.root.appendingPathComponent("resource-updated.bin")
    try Data(repeating: 0x31, count: 700).write(to: resource)
    try Data(repeating: 0xA6, count: 1536).write(to: updatedResource)
    let reference = fixture.root.appendingPathComponent("reference-nand.img")
    try ImageBuilder.buildNAND(at: reference, spec: spec, resource: resource)
    let managed = fixture.library.paths(for: context.device).nand
    try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                       role: .nand, expectedSize: Int64(spec.imageSize),
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.buildNAND(to: descriptor, spec: spec, resource: resource)
    }
    #expect(try Data(contentsOf: managed) == Data(contentsOf: reference))

    try ImageBuilder.updateNANDResource(at: reference, spec: spec, resource: updatedResource)
    try ManagedImageTransaction.update(library: fixture.library, device: context.device,
                                       role: .nand, whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.updateNANDResource(at: descriptor, spec: spec, resource: updatedResource)
    }
    #expect(try Data(contentsOf: managed) == Data(contentsOf: reference))
}

@Test func managedSystemNANDDescriptorBuildAndUpdateMatchesPathBuilder() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let spec = NANDSpec(pageSize: 2048, oobSize: 16, pagesPerBlock: 4, blocks: 4,
                        resourceImage: "", resourceFirstPage: 0, resourcePages: 0,
                        systemPages: 6, dataStartPage: 6)
    var profile = fixture.profile
    profile.storage.nand = spec
    try fixture.library.saveProfile(profile)
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }

    let package = fixture.root.appendingPathComponent("firmware", isDirectory: true)
    let system = package.appendingPathComponent("system", isDirectory: true)
    try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
    let resourceFile = system.appendingPathComponent("resource.bin")
    try Data(repeating: 0x24, count: 100).write(to: resourceFile)
    let reference = fixture.root.appendingPathComponent("reference-system-nand.img")
    try ImageBuilder.buildNAND(at: reference, spec: spec, resource: nil, systemDir: package)
    let managed = fixture.library.paths(for: context.device).nand
    try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                       role: .nand, expectedSize: Int64(spec.imageSize),
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.buildNAND(to: descriptor, spec: spec, resource: nil, systemDir: package)
    }
    #expect(try Data(contentsOf: managed) == Data(contentsOf: reference))

    try Data(repeating: 0xB9, count: 700).write(to: resourceFile)
    try ImageBuilder.updateSystemNAND(at: reference, spec: spec, systemDir: package)
    try ManagedImageTransaction.update(library: fixture.library, device: context.device,
                                       role: .nand, whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.updateSystemNAND(at: descriptor, spec: spec, systemDir: package)
    }
    #expect(try Data(contentsOf: managed) == Data(contentsOf: reference))
}

@Test func managedEMMCDescriptorBuildAndUpdatePreservesGPT() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let spec = EMMCSpec(sizeGiB: 1, romfs: ["boot"], blank: [.init(name: "user", mib: 1)])
    var profile = fixture.profile
    profile.storage.emmc = spec
    try fixture.library.saveProfile(profile)
    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    defer { context.release() }

    let firmwareA = fixture.root.appendingPathComponent("firmware-a", isDirectory: true)
    let firmwareB = fixture.root.appendingPathComponent("firmware-b", isDirectory: true)
    try FileManager.default.createDirectory(at: firmwareA, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: firmwareB, withIntermediateDirectories: false)
    try Data("firmware-a".utf8).write(to: firmwareA.appendingPathComponent("vela_boot.bin"))
    let updatedBytes = Data("new-firmware-image".utf8)
    try updatedBytes.write(to: firmwareB.appendingPathComponent("vela_boot.bin"))
    let reference = fixture.root.appendingPathComponent("reference-emmc.img")
    try ImageBuilder.buildEMMC(at: reference, spec: spec, firmwareDirectory: firmwareA)
    let imageSize = Int64(1) << 30
    try ManagedImageTransaction.create(library: fixture.library, device: context.device,
                                       role: .emmc, expectedSize: imageSize,
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) { descriptor in
        try ImageBuilder.buildEMMC(to: descriptor, spec: spec, firmwareDirectory: firmwareA)
    }
    let referenceGPT = try ImageBuilder.readGPT(reference)
    let managedGPT = try ManagedImageTransaction.withRead(
        library: fixture.library, device: context.device, role: .emmc,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
    ) { descriptor, size in
        #expect(size == imageSize)
        return try ImageBuilder.readGPT(from: descriptor, imageSize: size)
    }
    #expect(managedGPT == referenceGPT)
    #expect(try ManagedImageTransaction.withRead(
        library: fixture.library, device: context.device, role: .emmc,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
    ) { descriptor, size in
        try ImageBuilder.canUpdateEMMC(from: descriptor, imageSize: size,
                                       spec: spec, firmwareDirectory: firmwareB)
    })

    #expect(try ImageBuilder.updateEMMC(at: reference, spec: spec,
                                        firmwareDirectory: firmwareB))
    #expect(try ManagedImageTransaction.updateResult(
        library: fixture.library, device: context.device, role: .emmc,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock,
        expectedSize: imageSize, publishWhen: { $0 }
    ) { descriptor in
        try ImageBuilder.updateEMMC(at: descriptor, imageSize: imageSize,
                                    spec: spec, firmwareDirectory: firmwareB)
    })
    let updatedGPT = try ManagedImageTransaction.withRead(
        library: fixture.library, device: context.device, role: .emmc,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
    ) { descriptor, size in
        try ImageBuilder.readGPT(from: descriptor, imageSize: size)
    }
    #expect(updatedGPT == referenceGPT)
    guard let boot = updatedGPT.first(where: { $0.name == "boot" }) else {
        #expect(Bool(false), "The GPT is missing its boot partition")
        return
    }
    func readRange(_ descriptor: Int32, offset: off_t, count: Int) throws -> Data {
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { buffer in
            pread(descriptor, buffer.baseAddress, buffer.count, offset)
        }
        guard read == count else { throw MirageError.io("Cannot read test eMMC range") }
        return data
    }
    let managedContent = try ManagedImageTransaction.withRead(
        library: fixture.library, device: context.device, role: .emmc,
        whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
    ) { descriptor, _ in
        try readRange(descriptor, offset: off_t(boot.offset), count: updatedBytes.count + 32)
    }
    let referenceFD = open(reference.path, O_RDONLY | O_CLOEXEC)
    #expect(referenceFD >= 0)
    defer { if referenceFD >= 0 { close(referenceFD) } }
    let referenceContent = try readRange(referenceFD, offset: off_t(boot.offset),
                                         count: updatedBytes.count + 32)
    #expect(managedContent == referenceContent)
}

@Test func rewriteFactoryFailurePreservesManagedImageAndDeviceMetadata() throws {
    let fixture = try VerificationFixture()
    defer { fixture.close() }
    let paths = fixture.library.paths(for: fixture.device)
    try ImageBuilder.createErasedNOR(at: paths.nor, size: 16384)
    try ImageBuilder.writeFactory(into: paths.nor, part: fixture.profile.storage.factory,
                                  properties: fixture.factoryProperties)

    let context = try fixture.library.lockDeviceAndProfile(fixture.device.id)
    var changed = context.device
    changed.identity.serial = "T2"
    try fixture.library.saveDevice(changed, whileHolding: context.deviceLock)
    context.release()

    let imageBefore = try Data(contentsOf: paths.nor)
    let metadataURL = paths.root.appendingPathComponent("device.json")
    let metadataBefore = try Data(contentsOf: metadataURL)
    let failingStorage = DeviceStorage(library: fixture.library,
                                       beforeManagedImageUpdateForTesting: { _, descriptor in
        try ManagedImageTransaction.writeAll(descriptor, data: Data("partial rewrite".utf8), offset: 0)
        throw InjectedImageWriteFailure()
    })
    var rejected = false
    do {
        try failingStorage.rewriteFactory(&changed)
    } catch {
        rejected = true
    }

    #expect(rejected)
    #expect(try Data(contentsOf: paths.nor) == imageBefore)
    #expect(try Data(contentsOf: metadataURL) == metadataBefore)
}
#endif
