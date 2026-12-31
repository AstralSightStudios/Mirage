import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A file system of a shut-down device: a partition of one of its storage
/// images.
public struct DeviceVolume: Identifiable, Hashable, Sendable {
    public enum Format: String, Sendable {
        case exfat = "exFAT", yaffs2 = "yaffs2", romfs = "romfs"
    }

    public var id: String { name }
    /// Partition name.
    public var name: String
    /// Where the firmware mounts it.
    public var mountPoint: String?
    public var format: Format
    public var size: Int64
    public var writable: Bool
    /// A romfs partition whose image can be swapped for another.
    public var replaceable: Bool

    var image: URL
    var offset: UInt64
    var nandPages: Range<Int>?

    public var title: String { mountPoint ?? name }
}

#if DEBUG
private final class DeviceFilesTestingHooks: @unchecked Sendable {
    typealias FileSystemFactory = @Sendable (DeviceVolume, DeviceProfile) throws -> GuestFileSystem

    private let lock = NSLock()
    private var fileSystemFactory: FileSystemFactory?
    private var imageReplacementHook: (@Sendable () -> Void)?
    private var offlineMutationHook: (@Sendable (Int32?) throws -> Void)?

    func setFileSystemFactory(_ factory: FileSystemFactory?) {
        lock.lock()
        defer { lock.unlock() }
        fileSystemFactory = factory
    }

    func makeFileSystemFactory() -> FileSystemFactory? {
        lock.lock()
        defer { lock.unlock() }
        return fileSystemFactory
    }

    func setImageReplacementHook(_ hook: (@Sendable () -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        imageReplacementHook = hook
    }

    func runImageReplacementHook() {
        lock.lock()
        let hook = imageReplacementHook
        lock.unlock()
        hook?()
    }

    func setOfflineMutationHook(_ hook: (@Sendable (Int32?) throws -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        offlineMutationHook = hook
    }

    func runOfflineMutationHook(stagedDescriptor: Int32?) throws {
        lock.lock()
        let hook = offlineMutationHook
        lock.unlock()
        try hook?(stagedDescriptor)
    }
}
#endif

public enum DeviceFiles {
#if DEBUG
    private static let testingHooks = DeviceFilesTestingHooks()

    static func setTestingFileSystemFactory(
        _ factory: (@Sendable (DeviceVolume, DeviceProfile) throws -> GuestFileSystem)?
    ) {
        testingHooks.setFileSystemFactory(factory)
    }

    static func setTestingImageReplacementHook(_ hook: (@Sendable () -> Void)?) {
        testingHooks.setImageReplacementHook(hook)
    }

    static func setTestingOfflineMutationHook(_ hook: (@Sendable (Int32?) throws -> Void)?) {
        testingHooks.setOfflineMutationHook(hook)
    }
#endif

    /// Directories whose entries cannot be stat'ed on a running device:
    /// rpmsgfs mounts of cores the emulator does not run (Watch S5's audio
    /// DSP at /mnt/audio) never answer.
    public static func unstatableDirectories(profile: DeviceProfile) -> Set<String> {
        (profile.storage.emmc != nil || profile.chip == "best1502p") ? ["/mnt"] : []
    }

    public static func offlineVolumes(library: MirageLibrary, deviceID: UUID) throws -> [DeviceVolume] {
        let context = try library.lockDeviceAndProfile(deviceID)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)
        return try resolveVolumes(device: context.device, profile: context.profile, library: library)
    }

    /// Runs the complete operation while holding the current device/profile locks.
    /// The supplied handle is invalidated before those locks are released.
    public static func withOfflineFileSystem<T: Sendable>(
        library: MirageLibrary,
        deviceID: UUID,
        volumeName: String,
        operation: (OfflineGuestFileSystem) async throws -> T
    ) async throws -> T {
        let context = try library.lockDeviceAndProfile(deviceID)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)
        let volumes = try resolveVolumes(device: context.device, profile: context.profile, library: library)
        guard let volume = volumes.first(where: { $0.name == volumeName || $0.mountPoint == volumeName }) else {
            throw MirageError.notFound("Offline volume \(volumeName) no longer exists")
        }
        let image = try openManagedImage(volume.image)
        guard let image else { throw MirageError.notFound("Backing image for \(volume.title) is missing") }
        do {
            try validate(volume, profile: context.profile, image: image)
            let fileSystem: GuestFileSystem
            #if DEBUG
            if let factory = testingHooks.makeFileSystemFactory() {
                try image.close()
                fileSystem = try factory(volume, context.profile)
            } else {
                fileSystem = try open(volume, profile: context.profile, image: image)
            }
            #else
            fileSystem = try open(volume, profile: context.profile, image: image)
            #endif
            let device = context.device
            let profile = context.profile
            let deviceLock = context.deviceLock
            let profileLock = context.profileLock
            let mutationHandler: OfflineGuestFileSystem.MutationHandler = { mutation in
                try await transactOfflineMutation(
                    library: library, device: device, profile: profile, volume: volume,
                    whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock,
                    mutation: mutation
                ) { descriptor in
                    #if DEBUG
                    try testingHooks.runOfflineMutationHook(stagedDescriptor: descriptor)
                    #endif
                }
            }
            let scoped = OfflineGuestFileSystem(fileSystem, mutationHandler: mutationHandler)
            do {
                let result = try await operation(scoped)
                await scoped.invalidateAndDrain()
                return result
            } catch {
                await scoped.invalidateAndDrain()
                try? image.close()
                throw error
            }
        } catch {
            try? image.close()
            throw error
        }
    }

    public static func replaceOfflineImage(library: MirageLibrary, deviceID: UUID,
                                           volumeName: String, with source: URL) throws {
        let context = try library.lockDeviceAndProfile(deviceID)
        defer { context.release() }
        try RuntimeOwnerGate.requireInactive(library: library, device: context.device,
                                             whileHolding: context.deviceLock)
        let volumes = try resolveVolumes(device: context.device, profile: context.profile, library: library)
        guard let volume = volumes.first(where: { $0.name == volumeName || $0.mountPoint == volumeName }) else {
            throw MirageError.notFound("Offline volume \(volumeName) no longer exists")
        }
        #if canImport(Darwin) || canImport(Glibc) || os(Windows)
        let role = try imageRole(for: volume, paths: library.paths(for: context.device))
        try ManagedImageTransaction.update(
            library: library, device: context.device, role: role,
            whileHoldingDevice: context.deviceLock, whileHoldingProfile: context.profileLock
        ) { descriptor in
            let image = try duplicateImageHandle(descriptor)
            defer { try? image.close() }
            try validate(volume, profile: context.profile, image: image)
            try replaceImage(volume, with: source, profile: context.profile, image: image)
        }
        #else
        throw MirageError.invalid("Managed image access is unavailable on this platform")
        #endif
    }

    private static func resolveVolumes(device: VirtualDevice, profile: DeviceProfile,
                                       library: MirageLibrary) throws -> [DeviceVolume] {
        let paths = library.paths(for: device)
        var out: [DeviceVolume] = []
        if let emmc = profile.storage.emmc, let image = try openManagedImage(paths.emmc) {
            defer { try? image.close() }
            let size = try imageSize(image)
            let parts = try ImageBuilder.readGPT(from: image, imageSize: size,
                                                 name: paths.emmc.lastPathComponent)
            let mounts = ["data": "/data", "nv": "/nv", "userlog": "/log", "app": "/resource/app",
                          "health": "/resource/health", "misc": "/resource/misc", "system": "/resource/system",
                          "vendor": "/vendor", "font": "/font", "i18n": "/i18n", "quickapp": "/quickapp",
                          "watchface": "/watchface", "cp_image": "/cp_image", "audio_image": "/audio_image"]
            for part in parts {
                let blank = emmc.blank.contains { $0.name == part.name }
                let signature = try readImage(image, offset: UInt64(part.offset) + (blank ? 3 : 0),
                                              count: blank ? 8 : 8)
                let format: DeviceVolume.Format
                if blank {
                    guard signature == Data("EXFAT   ".utf8) else { continue }
                    format = .exfat
                } else {
                    guard RomFSVolume.isRomFS(signature) else { continue }
                    format = .romfs
                }
                out.append(DeviceVolume(name: part.name, mountPoint: mounts[part.name], format: format,
                                        size: Int64(part.size), writable: blank, replaceable: !blank,
                                        image: paths.emmc, offset: UInt64(part.offset)))
            }
        }
        if let nand = profile.storage.nand, let image = try openManagedImage(paths.nand) {
            defer { try? image.close() }
            let pageBytes = Int64(nand.pageSize)
            if let system = nand.systemPages {
                out.append(DeviceVolume(name: "nand_system", mountPoint: "/system", format: .yaffs2,
                                        size: Int64(system) * pageBytes, writable: true, replaceable: false,
                                        image: paths.nand, offset: 0, nandPages: 0..<system))
            } else if nand.resourcePages > 0 {
                let pages = nand.resourceFirstPage..<(nand.resourceFirstPage + nand.resourcePages)
                let resource = try readNAND(image, spec: nand, pages: pages)
                guard RomFSVolume.isRomFS(resource) else {
                    throw MirageError.invalid("NAND resource partition is not a romfs image")
                }
                let offset = UInt64(nand.resourceFirstPage * (nand.pageSize + nand.oobSize))
                out.append(DeviceVolume(name: "resource", mountPoint: "/resource", format: .romfs,
                                        size: Int64(nand.resourcePages) * pageBytes, writable: false,
                                        replaceable: true, image: paths.nand, offset: offset,
                                        nandPages: pages))
            }
            let first = nand.dataFirstPage
            out.append(DeviceVolume(name: "nand_data", mountPoint: "/data", format: .yaffs2,
                                    size: Int64(nand.dataPageCount) * pageBytes, writable: true,
                                    replaceable: false, image: paths.nand, offset: 0,
                                    nandPages: first..<(first + nand.dataPageCount)))
        }
        return out.sorted { ($0.writable ? 0 : 1, $0.title) < ($1.writable ? 0 : 1, $1.title) }
    }

    private static func open(_ volume: DeviceVolume, profile: DeviceProfile,
                             image: FileHandle) throws -> GuestFileSystem {
        switch volume.format {
        case .exfat:
            return try ExFATVolume(handle: image, offset: volume.offset,
                                   size: UInt64(volume.size), writable: volume.writable)
        case .yaffs2:
            guard let nand = profile.storage.nand, let pages = volume.nandPages else {
                throw MirageError.invalid("No NAND layout")
            }
            return try YaffsVolume(handle: image,
                                   layout: .init(spec: nand, firstPage: pages.lowerBound, pages: pages.count),
                                   writable: volume.writable)
        case .romfs:
            if let pages = volume.nandPages, let nand = profile.storage.nand {
                let data = try readNAND(image, spec: nand, pages: pages)
                try image.close()
                return try RomFSVolume(data: data)
            }
            return try RomFSVolume(handle: image, offset: volume.offset, size: UInt64(volume.size))
        }
    }

    private static func replaceImage(_ volume: DeviceVolume, with source: URL,
                                     profile: DeviceProfile, image: FileHandle) throws {
        guard volume.replaceable else { throw MirageError.invalid("\(volume.title) cannot be replaced") }
        let data = try Data(contentsOf: source, options: .alwaysMapped)
        guard RomFSVolume.isRomFS(data) else {
            throw MirageError.invalid("\(source.lastPathComponent) is not a romfs image")
        }
        guard Int64(data.count) <= volume.size else {
            throw MirageError.invalid("\(source.lastPathComponent) (\(data.count) bytes) does not fit \(volume.title) (\(volume.size) bytes)")
        }
        #if DEBUG
        testingHooks.runImageReplacementHook()
        #endif
        if let pages = volume.nandPages, let nand = profile.storage.nand {
            let stride = nand.pageSize + nand.oobSize
            var page = pages.lowerBound
            var offset = 0
            var batch = Data()
            while offset < data.count {
                var encodedPage = Data(repeating: 0xFF, count: stride)
                let end = min(data.count, offset + nand.pageSize)
                encodedPage.replaceSubrange(0..<(end - offset), with: data[offset..<end])
                batch.append(encodedPage)
                offset = end
                page += 1
                if batch.count >= 1 << 22 || offset >= data.count {
                    try image.seek(toOffset: UInt64((page - batch.count / stride) * stride))
                    try image.write(contentsOf: batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
        } else {
            try image.seek(toOffset: volume.offset)
            try image.write(contentsOf: data)
        }
        try image.synchronize()
    }

    private static func transactOfflineMutation(
        library: MirageLibrary,
        device: VirtualDevice,
        profile: DeviceProfile,
        volume: DeviceVolume,
        whileHoldingDevice deviceLock: DeviceLaunchLock,
        whileHoldingProfile profileLock: ProfileLaunchLock,
        mutation: OfflineGuestFileSystem.Mutation,
        afterMutation: (Int32) throws -> Void
    ) async throws -> GuestFileSystem {
        #if canImport(Darwin) || canImport(Glibc) || os(Windows)
        let role = try imageRole(for: volume, paths: library.paths(for: device))
        try await ManagedImageTransaction.updateResultAsync(
            library: library, device: device, role: role,
            whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock
        ) { descriptor in
            let stagedImage = try duplicateImageHandle(descriptor)
            defer { try? stagedImage.close() }
            try validate(volume, profile: profile, image: stagedImage)
            let stagedFileSystem = try open(volume, profile: profile, image: stagedImage)
            try await mutation(stagedFileSystem)
            try afterMutation(descriptor)
        }

        return try ManagedImageTransaction.withRead(
            library: library, device: device, role: role,
            whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock
        ) { descriptor, _ in
            let publishedImage = try duplicateImageHandle(descriptor)
            try validate(volume, profile: profile, image: publishedImage)
            return try open(volume, profile: profile, image: publishedImage)
        }
        #else
        throw MirageError.invalid("Managed offline mutations are unavailable on this platform")
        #endif
    }

    private static func imageRole(for volume: DeviceVolume, paths: DevicePaths) throws -> DeviceStorage.ImageFile.Role {
        let candidates: [(DeviceStorage.ImageFile.Role, URL)] = [
            (.mainNOR, paths.nor), (.sensorNOR, paths.sensorNOR),
            (.nand, paths.nand), (.emmc, paths.emmc)
        ]
        guard let role = candidates.first(where: {
            $0.1.standardizedFileURL == volume.image.standardizedFileURL
        })?.0 else {
            throw MirageError.invalid("Offline volume is not backed by a managed device image")
        }
        return role
    }

    #if canImport(Darwin) || canImport(Glibc) || os(Windows)
    private static func duplicateImageHandle(_ descriptor: Int32) throws -> FileHandle {
        #if os(Windows)
        let duplicate = try MirageFileIO.duplicate(descriptor)
        #elseif canImport(Darwin)
        let duplicate = Darwin.dup(descriptor)
        guard duplicate >= 0 else {
            throw MirageError.io("Cannot duplicate managed image descriptor: \(String(cString: strerror(errno)))")
        }
        #else
        let duplicate = Glibc.dup(descriptor)
        guard duplicate >= 0 else {
            throw MirageError.io("Cannot duplicate managed image descriptor: \(String(cString: strerror(errno)))")
        }
        #endif
        return FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
    }
    #endif

    private static func validate(_ volume: DeviceVolume, profile: DeviceProfile,
                                 image: FileHandle) throws {
        let size = try imageSize(image)
        switch volume.format {
        case .exfat:
            try validateEMMCVolume(volume, image: image, imageSize: size)
        case .romfs where volume.nandPages == nil:
            try validateEMMCVolume(volume, image: image, imageSize: size)
        case .yaffs2, .romfs:
            guard let nand = profile.storage.nand, let pages = volume.nandPages,
                  pages.lowerBound >= 0, pages.upperBound <= nand.blocks * nand.pagesPerBlock,
                  pages.lowerBound < pages.upperBound else {
                throw MirageError.invalid("Offline NAND volume no longer matches the profile")
            }
            if volume.format == .romfs {
                let data = try readNAND(image, spec: nand, pages: pages)
                guard RomFSVolume.isRomFS(data) else { throw MirageError.invalid("NAND resource is no longer romfs") }
            }
        }
    }

    private static func validateEMMCVolume(_ volume: DeviceVolume, image: FileHandle,
                                           imageSize: Int64) throws {
            let parts = try ImageBuilder.readGPT(from: image, imageSize: imageSize,
                                                 name: volume.image.lastPathComponent)
            guard parts.contains(where: { $0.name == volume.name && $0.offset == volume.offset && $0.size == volume.size }) else {
                throw MirageError.invalid("Offline volume changed while it was being resolved")
            }
            let signature = try readImage(image,
                                          offset: volume.offset + (volume.format == .exfat ? 3 : 0), count: 8)
            let matches = volume.format == .exfat
                ? signature == Data("EXFAT   ".utf8)
                : RomFSVolume.isRomFS(signature)
            guard matches else { throw MirageError.invalid("Offline volume format changed") }
    }

    private static func openManagedImage(_ url: URL, writable: Bool = false) throws -> FileHandle? {
        #if canImport(Darwin) || canImport(Glibc)
        let flags = (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC
        #if canImport(Darwin)
        let descriptor = Darwin.open(url.path, flags)
        #else
        let descriptor = Glibc.open(url.path, flags)
        #endif
        if descriptor < 0 {
            if errno == ENOENT {
                var named = stat()
                if lstat(url.path, &named) != 0, errno == ENOENT { return nil }
            }
            throw MirageError.io("Cannot safely open managed image: \(String(cString: strerror(errno)))")
        }
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG else {
            #if canImport(Darwin)
            Darwin.close(descriptor)
            #else
            Glibc.close(descriptor)
            #endif
            throw MirageError.io("Managed image path changed or is not a regular file")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        #elseif os(Windows)
        if writable {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let fd = try MirageFileIO.openReadWrite(url, createNew: false)
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            guard let fd = try MirageFileIO.openReadOnly(url) else { return nil }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        #else
        throw MirageError.invalid("Managed image access is unavailable on this platform")
        #endif
    }

    private static func imageSize(_ handle: FileHandle) throws -> Int64 {
        #if os(Windows)
        let saved = try handle.offset()
        defer { try? handle.seek(toOffset: saved) }
        return Int64(try handle.seekToEnd())
        #else
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 else {
            throw MirageError.io("Cannot read managed image size")
        }
        return Int64(info.st_size)
        #endif
    }

    private static func readImage(_ handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        guard offset <= UInt64(Int64.max), count >= 0 else { throw MirageError.io("Invalid image read range") }
        #if os(Windows)
        let saved = try handle.offset()
        defer { try? handle.seek(toOffset: saved) }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw MirageError.io("Cannot read managed image")
        }
        return data
        #else
        return try MirageFileIO.readAll(handle.fileDescriptor, offset: Int64(offset), count: count)
        #endif
    }

    private static func readNAND(_ handle: FileHandle, spec: NANDSpec, pages: Range<Int>) throws -> Data {
        let stride = spec.pageSize + spec.oobSize
        var output = Data(capacity: pages.count * spec.pageSize)
        for page in pages {
            let raw = try readImage(handle, offset: UInt64(page * stride), count: stride)
            output.append(raw.prefix(spec.pageSize))
            if output.count >= 16, RomFSVolume.isRomFS(output) {
                let size = Int(output.be32(8))
                if size >= 32, size <= pages.count * spec.pageSize, output.count >= size {
                    return Data(output.prefix(size))
                }
            }
        }
        return output
    }

    /// The data bytes of a page range (the image interleaves OOB areas).
    private static func readNAND(_ url: URL, spec: NANDSpec, pages: Range<Int>) throws -> Data {
        let handle = try openImageFileHandle(url, writable: false)
        defer { try? handle.close() }
        return try readNAND(handle, spec: spec, pages: pages)
    }
}
