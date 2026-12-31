import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Builds and maintains a device's storage images.
public struct DeviceStorage: Sendable {
    public let library: MirageLibrary
#if DEBUG
    private let beforeManagedImageUpdateForTesting: (@Sendable (ImageFile.Role, Int32) throws -> Void)?
#endif

    public struct VerificationRequirements: Sendable {
        public let expectedProfile: DeviceProfile
        public let imageByteCounts: [ImageFile.Role: Int64]
        public let contentFirmwareID: String
        public let factoryProperties: [FactoryIdentity.Property]
        let libraryRoot: String
        let deviceID: UUID

        init(expectedProfile: DeviceProfile, imageByteCounts: [ImageFile.Role: Int64],
             contentFirmwareID: String, factoryProperties: [FactoryIdentity.Property],
             library: MirageLibrary, deviceID: UUID) {
            self.expectedProfile = expectedProfile
            self.imageByteCounts = imageByteCounts
            self.contentFirmwareID = contentFirmwareID
            self.factoryProperties = factoryProperties
            libraryRoot = library.root.standardizedFileURL.resolvingSymlinksInPath().path
            self.deviceID = deviceID
        }
    }

    public enum ExistingImagesState: Equatable, Sendable {
        case allMissing
        case verified
    }

    public struct StorageImageSummary: Identifiable, Hashable, Sendable {
        public var id: String { role.rawValue }
        public let role: ImageFile.Role
        public let exists: Bool
        public let size: Int64
        public let allocated: Int64
    }

    public struct StorageGPTPartition: Identifiable, Hashable, Sendable {
        public var id: String { "\(name):\(offset):\(size)" }
        public let name: String
        public let offset: Int
        public let size: Int
    }

    public struct StorageInspectionSnapshot: Sendable {
        public let device: VirtualDevice
        public let profile: DeviceProfile
        public let images: [StorageImageSummary]
        public let factoryProperties: [FactoryIdentity.Property]
        public let factoryError: String?
        public let partitions: [StorageGPTPartition]
        public let partitionsError: String?
    }

    public init(library: MirageLibrary) {
        self.library = library
#if DEBUG
        beforeManagedImageUpdateForTesting = nil
#endif
    }

#if DEBUG
    init(library: MirageLibrary,
         beforeManagedImageUpdateForTesting: @escaping @Sendable (ImageFile.Role, Int32) throws -> Void) {
        self.library = library
        self.beforeManagedImageUpdateForTesting = beforeManagedImageUpdateForTesting
    }
#endif

    public struct ImageFile: Identifiable, Sendable, Hashable {
        public var id: String { role.rawValue }
        public var role: Role
        public var url: URL
        public var exists: Bool
        /// Logical size.
        public var size: Int64
        /// Bytes actually allocated (eMMC images are sparse).
        public var allocated: Int64

        public enum Role: String, Sendable, CaseIterable {
            case mainNOR, sensorNOR, nand, emmc

            public var title: String {
                switch self {
                case .mainNOR: return "Boot NOR"
                case .sensorNOR: return "Sensor NOR"
                case .nand: return "SPI NAND"
                case .emmc: return "eMMC"
                }
            }

            public var detail: String {
                switch self {
                case .mainNOR: return "BL2, factory and parameter partitions; the AP firmware is installed on every boot"
                case .sensorNOR: return "Sensor hub flash: its firmware is installed on every boot, /misc keeps the factory data"
                case .nand: return "system (romfs or yaffs), /data (yaffs), coredump and nand_nv"
                case .emmc: return "GPT: firmware romfs partitions, nv, data and userlog (exFAT)"
                }
            }
        }
    }

#if DEBUG
    private final class InspectionTestingHooks: @unchecked Sendable {
        private let lock = NSLock()
        private var imageReadObserver: (@Sendable (ImageFile.Role) -> Void)?

        func setImageReadObserver(_ observer: (@Sendable (ImageFile.Role) -> Void)?) {
            lock.lock()
            defer { lock.unlock() }
            imageReadObserver = observer
        }

        func notifyImageRead(_ role: ImageFile.Role) {
            lock.lock()
            let observer = imageReadObserver
            lock.unlock()
            observer?(role)
        }
    }

    private static let inspectionTestingHooks = InspectionTestingHooks()

    static func setInspectionImageReadObserverForTesting(
        _ observer: (@Sendable (ImageFile.Role) -> Void)?
    ) {
        inspectionTestingHooks.setImageReadObserver(observer)
    }
#endif

    func images(of device: VirtualDevice, profile: DeviceProfile) -> [ImageFile] {
        let paths = library.paths(for: device)
        var roles: [(ImageFile.Role, URL)] = []
        if profile.storage.mainNOR { roles.append((.mainNOR, paths.nor)) }
        if profile.storage.sensorNORSize != nil { roles.append((.sensorNOR, paths.sensorNOR)) }
        if profile.storage.nand != nil { roles.append((.nand, paths.nand)) }
        if profile.storage.emmc != nil { roles.append((.emmc, paths.emmc)) }
        return roles.map { role, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
            return ImageFile(role: role, url: url, exists: FileManager.default.fileExists(atPath: url.path),
                             size: Int64(values?.fileSize ?? 0), allocated: Int64(values?.totalFileAllocatedSize ?? 0))
        }
    }

    func verifyExistingImages(of device: VirtualDevice, currentProfile: DeviceProfile,
                              requirements: VerificationRequirements,
                              whileHoldingDevice deviceLock: DeviceLaunchLock,
                              whileHoldingProfile profileLock: ProfileLaunchLock) throws -> ExistingImagesState {
        try deviceLock.assertHeld(library: library, deviceID: device.id)
        try profileLock.assertHeld(library: library, profileID: currentProfile.id)
        try RuntimeOwnerGate.requireInactive(library: library, device: device, whileHolding: deviceLock)

        let canonicalLibrary = library.root.standardizedFileURL.resolvingSymlinksInPath().path
        guard requirements.libraryRoot == canonicalLibrary,
              requirements.deviceID == device.id,
              requirements.expectedProfile.id == device.profileID,
              currentProfile.id == requirements.expectedProfile.id,
              currentProfile.qemuBoard == requirements.expectedProfile.qemuBoard,
              currentProfile.storage == requirements.expectedProfile.storage,
              requirements.contentFirmwareID == device.firmwareID else {
            throw MirageError.invalid("Storage verification requirements do not match this device, library, firmware, or profile")
        }

        let paths = library.paths(for: device)
        let allImagePaths: [(ImageFile.Role, URL)] = [
            (.mainNOR, paths.nor), (.sensorNOR, paths.sensorNOR),
            (.nand, paths.nand), (.emmc, paths.emmc),
        ]
        let requiredRoles = Set(roles(in: currentProfile))
        guard Set(requirements.imageByteCounts.keys) == requiredRoles,
              requirements.imageByteCounts.values.allSatisfy({ $0 > 0 }) else {
            throw MirageError.invalid("Storage verification image lengths do not match the profile")
        }

        #if canImport(Darwin) || canImport(Glibc) || os(Windows)
        var descriptors: [Int32] = []
        defer { descriptors.forEach { Self.closeVerifiedReadOnly($0) } }
        var present: [ImageFile.Role: (Int32, Int64)] = [:]
        for (role, url) in allImagePaths {
            if !requiredRoles.contains(role) {
                try Self.requireDisabledImageMissing(at: url, role: role)
                continue
            }
            guard let opened = try Self.openVerifiedReadOnly(at: url, title: role.title, operation: "open") else {
                continue
            }
            descriptors.append(opened.descriptor)
            present[role] = (opened.descriptor, opened.size)
        }

        if present.isEmpty {
            guard device.storage.builtAt == nil,
                  device.storage.contentFirmwareID == nil,
                  device.storage.factoryProperties.isEmpty else {
                throw MirageError.invalid("Missing storage images do not have a pristine device record")
            }
            return .allMissing
        }
        guard Set(present.keys) == requiredRoles else {
            throw MirageError.invalid("Storage image set is partial")
        }
        for (role, (_, size)) in present {
            guard requirements.imageByteCounts[role] == size else {
                throw MirageError.invalid("\(role.title) image length does not match verified storage")
            }
        }
        let factoryRole: ImageFile.Role = currentProfile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        guard device.storage.builtAt != nil,
              device.storage.contentFirmwareID == requirements.contentFirmwareID,
              device.storage.factoryProperties == requirements.factoryProperties,
              let factoryDescriptor = present[factoryRole]?.0 else {
            throw MirageError.invalid("Device storage provenance or factory projection does not match verification")
        }
        let actualFactory = try ImageBuilder.readFactory(from: factoryDescriptor,
                                                        part: currentProfile.storage.factory)
        guard actualFactory == requirements.factoryProperties else {
            throw MirageError.invalid("Backing-image factory properties do not match verified storage")
        }
        return .verified
        #else
        throw MirageError.invalid("Safe managed-image verification is unavailable on this platform")
        #endif
    }

    public func inspectOffline(deviceID: UUID) async throws -> StorageInspectionSnapshot {
        let context = try library.lockDeviceAndProfile(deviceID)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)

        #if canImport(Darwin) || canImport(Glibc) || os(Windows)
        let paths = library.paths(for: context.device)
        let configured = roles(in: context.profile).map { role -> (ImageFile.Role, URL) in
            let url: URL
            switch role {
            case .mainNOR: url = paths.nor
            case .sensorNOR: url = paths.sensorNOR
            case .nand: url = paths.nand
            case .emmc: url = paths.emmc
            }
            return (role, url)
        }

        var descriptors: [ImageFile.Role: Int32] = [:]
        defer { descriptors.values.forEach { Self.closeVerifiedReadOnly($0) } }
        var summaries: [StorageImageSummary] = []
        for (role, url) in configured {
            guard let opened = try Self.openVerifiedReadOnly(at: url, title: role.title, operation: "inspect") else {
                summaries.append(.init(role: role, exists: false, size: 0, allocated: 0))
                continue
            }
            descriptors[role] = opened.descriptor
            summaries.append(.init(role: role, exists: true, size: opened.size, allocated: opened.allocated))
        }

        var factoryProperties: [FactoryIdentity.Property] = []
        var factoryError: String?
        let factoryRole: ImageFile.Role = context.profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        if let descriptor = descriptors[factoryRole] {
            do {
                #if DEBUG
                Self.inspectionTestingHooks.notifyImageRead(factoryRole)
                #endif
                factoryProperties = try ImageBuilder.readFactory(from: descriptor,
                                                                part: context.profile.storage.factory)
            } catch {
                factoryError = error.localizedDescription
            }
        } else {
            factoryError = "Factory image is missing"
        }

        var partitions: [StorageGPTPartition] = []
        var partitionsError: String?
        if context.profile.storage.emmc != nil {
            if let descriptor = descriptors[.emmc],
               let summary = summaries.first(where: { $0.role == .emmc }) {
                do {
                    #if DEBUG
                    Self.inspectionTestingHooks.notifyImageRead(.emmc)
                    #endif
                    let parsed = try ImageBuilder.readGPT(from: descriptor, imageSize: summary.size,
                                                          name: paths.emmc.lastPathComponent)
                    partitions = parsed.map { .init(name: $0.name, offset: $0.offset, size: $0.size) }
                } catch {
                    partitionsError = error.localizedDescription
                }
            } else {
                partitionsError = "eMMC image is missing"
            }
        }

        return StorageInspectionSnapshot(device: context.device, profile: context.profile,
                                          images: summaries,
                                          factoryProperties: factoryProperties,
                                          factoryError: factoryError,
                                          partitions: partitions,
                                          partitionsError: partitionsError)
        #else
        throw MirageError.invalid("Safe managed-image inspection is unavailable on this platform")
        #endif
    }

    #if canImport(Darwin) || canImport(Glibc) || os(Windows)
    private static func requireDisabledImageMissing(at url: URL, role: ImageFile.Role) throws {
        #if canImport(Darwin) || canImport(Glibc)
        var stale = stat()
        if lstat(url.path, &stale) == 0 || errno != ENOENT {
            throw MirageError.invalid("Unexpected image exists for disabled storage role \(role.rawValue)")
        }
        #else
        if FileManager.default.fileExists(atPath: url.path) {
            throw MirageError.invalid("Unexpected image exists for disabled storage role \(role.rawValue)")
        }
        #endif
    }

    private static func openVerifiedReadOnly(
        at url: URL, title: String, operation: String
    ) throws -> (descriptor: Int32, size: Int64, allocated: Int64)? {
        #if canImport(Darwin) || canImport(Glibc)
        #if canImport(Darwin)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        #else
        let descriptor = Glibc.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        #endif
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw MirageError.io("Cannot safely \(operation) \(title): \(String(cString: strerror(errno)))")
        }
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0,
              lstat(url.path, &named) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_size >= 0 else {
            closeVerifiedReadOnly(descriptor)
            throw MirageError.io("Storage image path changed or is not a regular file")
        }
        return (descriptor, Int64(opened.st_size), Int64(opened.st_blocks) * 512)
        #else
        guard let fd = try MirageFileIO.openReadOnly(url) else { return nil }
        do {
            let size = try MirageFileIO.size(of: fd)
            return (fd, size, size)
        } catch {
            MirageFileIO.close(fd)
            throw error
        }
        #endif
    }

    private static func closeVerifiedReadOnly(_ descriptor: Int32) {
        #if canImport(Darwin)
        Darwin.close(descriptor)
        #elseif canImport(Glibc)
        Glibc.close(descriptor)
        #else
        MirageFileIO.close(descriptor)
        #endif
    }
    #endif

    /// Runs an explicit Finder-reveal action while the device/profile locks
    /// are held, after opening and validating the managed image. The URL is
    /// never returned outside this lock scope.
    public func withOfflineImageURLForReveal<T>(deviceID: UUID, role: ImageFile.Role,
                                               _ body: (URL) throws -> T) throws -> T {
        let context = try library.lockDeviceAndProfile(deviceID)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)
        let paths = library.paths(for: context.device)
        let url: URL
        switch role {
        case .mainNOR: url = paths.nor
        case .sensorNOR: url = paths.sensorNOR
        case .nand: url = paths.nand
        case .emmc: url = paths.emmc
        }
        #if canImport(Darwin) || canImport(Glibc) || os(Windows)
        guard let opened = try Self.openVerifiedReadOnly(at: url, title: role.title, operation: "open") else {
            throw MirageError.notFound("\(role.title) image is missing or cannot be opened safely")
        }
        defer { Self.closeVerifiedReadOnly(opened.descriptor) }
        return try body(url)
        #else
        throw MirageError.invalid("Safe managed-image access is unavailable on this platform")
        #endif
    }

    func factoryNOR(of device: VirtualDevice, profile: DeviceProfile) -> URL {
        let paths = library.paths(for: device)
        return profile.storage.factory.flash == .mainNOR ? paths.nor : paths.sensorNOR
    }

    private func roles(in profile: DeviceProfile) -> [ImageFile.Role] {
        var roles: [ImageFile.Role] = []
        if profile.storage.mainNOR { roles.append(.mainNOR) }
        if profile.storage.sensorNORSize != nil { roles.append(.sensorNOR) }
        if profile.storage.nand != nil { roles.append(.nand) }
        if profile.storage.emmc != nil { roles.append(.emmc) }
        return roles
    }

    /// Builds every image from scratch: erased flashes with the factory
    /// partition, NAND / eMMC with the firmware's romfs content.
    public func provision(_ device: inout VirtualDevice, progress: ImageBuilder.Progress? = nil) async throws {
        let context = try library.lockDeviceAndProfile(device.id)
        defer { context.release() }
        device = context.device
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: context.deviceLock)
        try await provisionUnlocked(&device, whileHoldingDevice: context.deviceLock,
                                    whileHoldingProfile: context.profileLock, progress: progress)
        try library.saveDevice(device, whileHolding: context.deviceLock)
    }

    public func provisionIfMissing(_ device: inout VirtualDevice,
                                   expectedImageByteCounts: [ImageFile.Role: Int64],
                                   progress: ImageBuilder.Progress? = nil) async throws {
        let context = try library.lockDeviceAndProfile(device.id)
        defer { context.release() }
        device = context.device
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: context.deviceLock)
        let profile = context.profile
        let requiredRoles = Set(roles(in: profile))
        guard Set(expectedImageByteCounts.keys) == requiredRoles,
              expectedImageByteCounts.values.allSatisfy({ $0 > 0 }) else {
            throw MirageError.invalid("Expected image sizes do not match the profile's required storage roles")
        }
        guard device.storage.builtAt == nil, device.storage.contentFirmwareID == nil,
              device.storage.factoryProperties.isEmpty else {
            throw MirageError.invalid("provision-if-missing requires pristine storage metadata")
        }

        let paths = library.paths(for: device)
        let allPaths: [(ImageFile.Role, URL)] = [
            (.mainNOR, paths.nor), (.sensorNOR, paths.sensorNOR),
            (.nand, paths.nand), (.emmc, paths.emmc),
        ]
        #if canImport(Darwin)
        for (role, url) in allPaths {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                throw MirageError.invalid("Refusing provision-if-missing because \(role.title) already exists")
            }
            guard errno == ENOENT else {
                throw MirageError.io("Cannot safely inspect \(role.title) before provisioning")
            }
        }
        #else
        for (role, url) in allPaths where FileManager.default.fileExists(atPath: url.path) {
            throw MirageError.invalid("Refusing provision-if-missing because \(role.title) already exists")
        }
        #endif

        let (resolvedProfile, firmware) = try resolve(device)
        guard resolvedProfile.id == profile.id,
              resolvedProfile.storage == profile.storage else {
            throw MirageError.invalid("Profile changed while storage locks were held")
        }
        let sizes = expectedImageByteCounts
        if profile.storage.mainNOR {
            let imageInfo = try FirmwareImageInfo.read(
                apImage: library.firmwareDirectory(firmware.id).appendingPathComponent("vela_ap.bin"))
            guard let flashSize = imageInfo.flashSize,
                  sizes[.mainNOR] == Int64(flashSize) else {
                throw MirageError.invalid("Firmware main-NOR flash size is missing or does not match the evidence")
            }
        }
        if let sensorSize = profile.storage.sensorNORSize,
           sizes[.sensorNOR] != Int64(sensorSize) {
            throw MirageError.invalid("Sensor-NOR image size does not match the profile")
        }
        if let nand = profile.storage.nand,
           sizes[.nand] != Int64(nand.imageSize) {
            throw MirageError.invalid("NAND image size does not match the profile")
        }
        if let emmc = profile.storage.emmc {
            let (byteCount, overflow) = emmc.sizeGiB.multipliedReportingOverflow(by: 1 << 30)
            guard !overflow, byteCount > 0, sizes[.emmc] == Int64(byteCount) else {
                throw MirageError.invalid("eMMC image size does not match the profile")
            }
        }
        let factoryRole: ImageFile.Role = profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        guard let factorySize = sizes[factoryRole] else {
            throw MirageError.invalid("Factory flash is not a required storage image")
        }
        let (factoryEnd, factoryOverflow) = profile.storage.factory.offset
            .addingReportingOverflow(profile.storage.factory.size)
        guard profile.storage.factory.offset >= 0, profile.storage.factory.size > 0,
              !factoryOverflow, Int64(factoryEnd) <= factorySize else {
            throw MirageError.invalid("Factory partition does not fit its required storage image")
        }

        try await provisionUnlocked(&device, whileHoldingDevice: context.deviceLock,
                                    whileHoldingProfile: context.profileLock, progress: progress)
        let requirements = VerificationRequirements(expectedProfile: profile,
                                                    imageByteCounts: expectedImageByteCounts,
                                                    contentFirmwareID: firmware.id,
                                                    factoryProperties: device.storage.factoryProperties,
                                                    library: library, deviceID: device.id)
        guard try verifyExistingImages(of: device, currentProfile: profile, requirements: requirements,
                                       whileHoldingDevice: context.deviceLock,
                                       whileHoldingProfile: context.profileLock) == .verified else {
            throw MirageError.invalid("Newly provisioned images failed exact verification")
        }
        try library.saveDevice(device, whileHolding: context.deviceLock)
    }

    private func writeManagedImage(device: VirtualDevice, role: ImageFile.Role,
                                   expectedSize: Int64,
                                   whileHoldingDevice deviceLock: DeviceLaunchLock,
                                   whileHoldingProfile profileLock: ProfileLaunchLock,
                                   body: (Int32, Int64) throws -> Void) throws {
        if try ManagedImageTransaction.exists(library: library, device: device, role: role,
                                              whileHoldingDevice: deviceLock,
                                              whileHoldingProfile: profileLock) {
            try ManagedImageTransaction.updateResult(
                library: library, device: device, role: role,
                whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock,
                expectedSize: expectedSize
            ) { descriptor in
                try body(descriptor, ManagedImageTransaction.size(of: descriptor))
            }
        } else {
            try ManagedImageTransaction.create(
                library: library, device: device, role: role, expectedSize: expectedSize,
                whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock
            ) { descriptor in
                try body(descriptor, expectedSize)
            }
        }
    }

    func provisionUnlocked(_ device: inout VirtualDevice,
                           whileHoldingDevice deviceLock: DeviceLaunchLock,
                           whileHoldingProfile profileLock: ProfileLaunchLock,
                           progress: ImageBuilder.Progress? = nil) async throws {
        let (profile, firmware) = try resolve(device)
        let paths = library.paths(for: device)
        let fwDir = library.firmwareDirectory(firmware.id)
        try ManagedImageTransaction.validateDeviceDirectory(
            library: library, device: device,
            whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock)
        try FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        try device.identity.validate()
        try device.binding.validate()
        let props = ImageBuilder.factoryProperties(identity: device.identity, binding: device.binding)
        let factoryRole: ImageFile.Role = profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR

        if profile.storage.mainNOR {
            progress?(0, "Creating boot NOR")
            let info = try FirmwareImageInfo.read(apImage: fwDir.appendingPathComponent("vela_ap.bin"))
            let size = info.flashSize ?? 0x100_0000
            try writeManagedImage(device: device, role: .mainNOR, expectedSize: Int64(size),
                                  whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock) { descriptor, imageSize in
                try ImageBuilder.createErasedNOR(to: descriptor, size: size)
                if factoryRole == .mainNOR {
                    try ImageBuilder.writeFactory(into: descriptor, imageSize: imageSize,
                                                  part: profile.storage.factory, properties: props)
                }
            }
        }
        if let size = profile.storage.sensorNORSize {
            progress?(0, "Creating sensor NOR")
            try writeManagedImage(device: device, role: .sensorNOR, expectedSize: Int64(size),
                                  whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock) { descriptor, imageSize in
                try ImageBuilder.createErasedNOR(to: descriptor, size: size)
                if factoryRole == .sensorNOR {
                    try ImageBuilder.writeFactory(into: descriptor, imageSize: imageSize,
                                                  part: profile.storage.factory, properties: props)
                }
            }
        }
        guard (factoryRole == .mainNOR && profile.storage.mainNOR) ||
                (factoryRole == .sensorNOR && profile.storage.sensorNORSize != nil) else {
            throw MirageError.invalid("Factory partition does not belong to an enabled NOR image")
        }
        progress?(0, "Writing factory data")

        if let nand = profile.storage.nand {
            let res = fwDir.appendingPathComponent(nand.resourceImage)
            let resource = !nand.resourceImage.isEmpty && FileManager.default.fileExists(atPath: res.path) ? res : nil
            let imageDevice = device
            let binding = device.binding
            let btDatabase = BindSeed.btDatabase(firmwareDirectory: fwDir)
            try await runBlocking {
                try self.writeManagedImage(device: imageDevice, role: .nand,
                                           expectedSize: Int64(nand.imageSize),
                                           whileHoldingDevice: deviceLock,
                                           whileHoldingProfile: profileLock) { descriptor, _ in
                    try ImageBuilder.buildNAND(to: descriptor, spec: nand, resource: resource,
                                               systemDir: fwDir, progress: progress)
                    if profile.storage.factory.isRawInfo || profile.storage.factory.isP65Record {
                        try BindSeed.apply(to: descriptor, spec: nand, binding: binding,
                                           btDatabase: btDatabase)
                    }
                }
            }
            if device.binding.bound {
                let abDir = paths.astrobox
                try? FileManager.default.createDirectory(at: abDir, withIntermediateDirectories: true)
                let lk = BindSeed.linkKey(database: btDatabase)
                let linkKeysURL = abDir.appendingPathComponent("link-keys")
                let line = "\(device.identity.bluetoothAddress)=\(lk)\n"
                try? line.data(using: .utf8)?.write(to: linkKeysURL)
                AstroBoxLinkKeys.pushToExternal(mac: device.identity.bluetoothAddress,
                                                mirageLinkKeys: linkKeysURL,
                                                onlyIfExternalDirectoryExists: true)
            }
        }
        if let emmc = profile.storage.emmc {
            let (size, overflow) = emmc.sizeGiB.multipliedReportingOverflow(by: 1 << 30)
            guard !overflow, size > 0 else { throw MirageError.invalid("Invalid eMMC image size") }
            let imageDevice = device
            try await runBlocking {
                try self.writeManagedImage(device: imageDevice, role: .emmc,
                                           expectedSize: Int64(size),
                                           whileHoldingDevice: deviceLock,
                                           whileHoldingProfile: profileLock) { descriptor, _ in
                    try ImageBuilder.buildEMMC(to: descriptor, spec: emmc,
                                               firmwareDirectory: fwDir, progress: progress)
                }
            }
        }
        device.storage.builtAt = Date()
        device.storage.contentFirmwareID = firmware.id
        device.storage.factoryProperties = props
    }

    /// Rewrites /factory.prop after identity or binding changes. The rest
    /// of the factory filesystem is rebuilt too (it holds nothing else).
    public func rewriteFactory(_ device: inout VirtualDevice) throws {
        let context = try library.lockDeviceAndProfile(device.id)
        defer { context.release() }
        device = context.device
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: context.deviceLock)
        let (profile, _) = try resolve(device)
        try device.identity.validate()
        try device.binding.validate()
        let role: ImageFile.Role = profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        guard try ManagedImageTransaction.exists(library: library, device: device, role: role,
                                                 whileHoldingDevice: context.deviceLock,
                                                 whileHoldingProfile: context.profileLock) else {
            throw MirageError.notFound("The device's images have not been built yet")
        }
        let props = ImageBuilder.factoryProperties(identity: device.identity, binding: device.binding)
        try ManagedImageTransaction.update(library: library, device: device, role: role,
                                           whileHoldingDevice: context.deviceLock,
                                           whileHoldingProfile: context.profileLock) { descriptor in
#if DEBUG
            try self.beforeManagedImageUpdateForTesting?(role, descriptor)
#endif
            try ImageBuilder.writeFactory(into: descriptor,
                                          imageSize: ManagedImageTransaction.size(of: descriptor),
                                          part: profile.storage.factory, properties: props)
        }
        device.storage.factoryProperties = props
        try library.saveDevice(device, whileHolding: context.deviceLock)
    }

    func readFactory(of device: VirtualDevice) throws -> [FactoryIdentity.Property] {
        let context = try library.lockDeviceAndProfile(device.id)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)
        let role: ImageFile.Role = context.profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        return try ManagedImageTransaction.withRead(
            library: library, device: context.device, role: role,
            whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
        ) { descriptor, _ in
            try ImageBuilder.readFactory(from: descriptor, part: context.profile.storage.factory)
        }
    }

    /// Moves a device to another firmware. NAND resource / eMMC romfs
    /// partitions are rewritten in place when they fit, so user data
    /// survives; otherwise everything is rebuilt.
    public func switchFirmware(_ device: inout VirtualDevice, to firmware: Firmware,
                               progress: ImageBuilder.Progress? = nil) async throws -> Bool {
        let context = try library.lockDeviceAndProfile(device.id)
        defer { context.release() }
        device = context.device
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: context.deviceLock)
        let profile = context.profile
        guard profile.runs(firmware) else {
            throw MirageError.invalid("\(firmware.id) is not firmware for \(profile.name)")
        }
        device.firmwareID = firmware.id
        let firmwareDevice = device
        let deviceLock = context.deviceLock
        let profileLock = context.profileLock
        let fwDir = library.firmwareDirectory(firmware.id)
        var kept = true
        if let nand = profile.storage.nand,
           try ManagedImageTransaction.exists(library: library, device: firmwareDevice, role: .nand,
                                              whileHoldingDevice: deviceLock,
                                              whileHoldingProfile: profileLock) {
            if nand.systemPages != nil {
                try await runBlocking {
                    try ManagedImageTransaction.update(
                        library: self.library, device: firmwareDevice, role: .nand,
                        whileHoldingDevice: deviceLock,
                        whileHoldingProfile: profileLock
                    ) { descriptor in
                        try ImageBuilder.updateSystemNAND(at: descriptor, spec: nand,
                                                          systemDir: fwDir, progress: progress)
                    }
                }
            } else {
                let res = fwDir.appendingPathComponent(nand.resourceImage)
                try await runBlocking {
                    try ManagedImageTransaction.update(
                        library: self.library, device: firmwareDevice, role: .nand,
                        whileHoldingDevice: deviceLock,
                        whileHoldingProfile: profileLock
                    ) { descriptor in
                        try ImageBuilder.updateNANDResource(at: descriptor, spec: nand,
                                                            resource: res, progress: progress)
                    }
                }
            }
        }
        if let emmc = profile.storage.emmc,
           try ManagedImageTransaction.exists(library: library, device: firmwareDevice, role: .emmc,
                                              whileHoldingDevice: deviceLock,
                                              whileHoldingProfile: profileLock) {
            kept = try await runBlocking {
                try ManagedImageTransaction.updateResult(
                    library: self.library, device: firmwareDevice, role: .emmc,
                    whileHoldingDevice: deviceLock,
                    whileHoldingProfile: profileLock,
                    publishWhen: { $0 }
                ) { descriptor in
                    try ImageBuilder.updateEMMC(
                        at: descriptor, imageSize: ManagedImageTransaction.size(of: descriptor),
                        spec: emmc, firmwareDirectory: fwDir, progress: progress)
                }
            }
        }
        if !kept {
            try await provisionUnlocked(&device, whileHoldingDevice: context.deviceLock,
                                        whileHoldingProfile: context.profileLock, progress: progress)
            try library.saveDevice(device, whileHolding: context.deviceLock)
            return false
        }
        device.storage.contentFirmwareID = firmware.id
        try library.saveDevice(device, whileHolding: context.deviceLock)
        return true
    }

    /// "Erase All Content and Settings": rebuilds every image, keeping the
    /// device's identity and binding keys.
    public func erase(_ device: inout VirtualDevice, progress: ImageBuilder.Progress? = nil) async throws {
        try await provision(&device, progress: progress)
    }

    /// A copy of a device with its own identity and transactionally published images.
    public func duplicate(_ device: VirtualDevice, name: String) throws -> VirtualDevice {
        try duplicate(device, name: name, destinationID: UUID())
    }

    func duplicate(_ device: VirtualDevice, name: String, destinationID: UUID) throws -> VirtualDevice {
        guard destinationID != device.id else {
            throw MirageError.invalid("A duplicated device must have a distinct destination identity")
        }
        let sourcePaths = library.paths(for: device)
        let destinationPaths = DevicePaths(root: library.deviceDirectory(destinationID),
                                           shortID: String(destinationID.uuidString.prefix(8)).lowercased())
        let deviceLocks = try DeviceLaunchLock.acquireOrdered(for: [sourcePaths, destinationPaths])
        defer { deviceLocks.reversed().forEach { $0.release() } }
        guard let source = library.device(device.id) else { throw MirageError.notFound("Device not found") }
        guard !FileManager.default.fileExists(atPath: destinationPaths.root.path) else {
            throw MirageError.invalid("Destination device already exists")
        }
        let profileLocks = try ProfileLaunchLock.acquireOrdered(for: [(library, source.profileID),
                                                                       (library, source.profileID)])
        defer { profileLocks.reversed().forEach { $0.release() } }
        guard let profileLock = profileLocks.first else {
            throw MirageError.invalid("Profile lock token is missing")
        }
        guard let profile = library.profile(source.profileID) else {
            throw MirageError.notFound("Device profile \(source.profileID) does not exist")
        }
        guard let sourceLock = deviceLocks.first(where: { lock in
            (try? lock.assertHeld(for: sourcePaths)) != nil
        }) else { throw MirageError.invalid("Source lock token is missing") }
        try RuntimeOwnerGate.requireInactive(library: library, device: source,
                                             whileHolding: sourceLock)
        var copy = source
        copy.id = destinationID
        copy.name = name
        copy.createdAt = Date()
        copy.lastBootedAt = nil
        copy.identity = FactoryIdentity.generate(for: profile)
        copy.options.bluetoothPort = 0
        let dst = library.paths(for: copy)
        guard let destinationLock = deviceLocks.first(where: { lock in
            (try? lock.assertHeld(for: dst)) != nil
        }) else { throw MirageError.invalid("Destination lock token is missing") }
        try RuntimeOwnerGate.requireInactive(library: library, device: copy,
                                             whileHolding: destinationLock)
        #if os(Windows)
        try FileManager.default.createDirectory(at: dst.root, withIntermediateDirectories: false)
        #else
        guard mkdir(dst.root.path, mode_t(0o700)) == 0 else {
            throw MirageError.io("Cannot exclusively create the duplicate device directory: \(String(cString: strerror(errno)))")
        }
        #endif
        let props = ImageBuilder.factoryProperties(identity: copy.identity, binding: copy.binding)
        let factoryRole: ImageFile.Role = profile.storage.factory.flash == .mainNOR ? .mainNOR : .sensorNOR
        for image in images(of: source, profile: profile) where image.exists {
            try ManagedImageTransaction.withRead(
                library: library, device: source, role: image.role,
                whileHoldingDevice: sourceLock, whileHoldingProfile: profileLock
            ) { sourceDescriptor, imageSize in
                try ManagedImageTransaction.create(
                    library: library, device: copy, role: image.role, expectedSize: imageSize,
                    whileHoldingDevice: destinationLock, whileHoldingProfile: profileLock
                ) { destinationDescriptor in
                    try ManagedImageTransaction.copy(from: sourceDescriptor, size: imageSize,
                                                     to: destinationDescriptor)
                    if image.role == factoryRole {
                        try ImageBuilder.writeFactory(into: destinationDescriptor, imageSize: imageSize,
                                                      part: profile.storage.factory, properties: props)
                    }
                }
            }
            if image.role == factoryRole { copy.storage.factoryProperties = props }
        }
        try library.saveDevice(copy, whileHolding: destinationLock)
        return copy
    }

    func resolve(_ device: VirtualDevice) throws -> (DeviceProfile, Firmware) {
        let profile = try profileOf(device)
        guard let fw = library.firmware(device.firmwareID) else {
            throw MirageError.notFound("Firmware \(device.firmwareID) is not in the library")
        }
        return (profile, fw)
    }

    func profileOf(_ device: VirtualDevice) throws -> DeviceProfile {
        guard let p = library.profile(device.profileID) else {
            throw MirageError.notFound("Device profile \(device.profileID) does not exist")
        }
        return p
    }
}

/// Runs blocking file work off the cooperative pool.
func runBlocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            cont.resume(with: Result { try body() })
        }
    }
}
