import Foundation
#if canImport(Darwin)
import Darwin

@_silgen_name("flock")
private func mirageFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// A process-shared, non-blocking lock for one library device's lifecycle and
/// backing-image operations. The lock file is permanent: removing or replacing
/// it would allow two processes to lock different inodes for the same device.
public final class DeviceLaunchLock: @unchecked Sendable {
    private let fileLock: StableLaunchFileLock
    private let libraryPath: String
    private let deviceID: UUID

    var fileDescriptor: Int32 { fileLock.fileDescriptor }

    private init(fileLock: StableLaunchFileLock, libraryPath: String, deviceID: UUID) {
        self.fileLock = fileLock
        self.libraryPath = libraryPath
        self.deviceID = deviceID
    }

    public static func acquire(for paths: DevicePaths) throws -> DeviceLaunchLock {
        let location = try lockLocation(for: paths)
        let lock = try StableLaunchFileLock(directory: location.directory, fileName: location.fileName)
        return DeviceLaunchLock(fileLock: lock, libraryPath: location.libraryPath,
                                deviceID: location.deviceID)
    }

    /// Acquires a set in canonical pathname order and releases a partial set
    /// in reverse order if any non-blocking acquisition fails.
    public static func acquireOrdered(for paths: [DevicePaths]) throws -> [DeviceLaunchLock] {
        let locations = try paths.map(lockLocation(for:))
        let ordered = locations.sorted { $0.lockPath < $1.lockPath }
        guard Set(ordered.map(\.lockPath)).count == ordered.count else {
            throw MirageError.invalid("Duplicate device launch lock path")
        }
        var acquired: [DeviceLaunchLock] = []
        do {
            for location in ordered {
                let lock = try StableLaunchFileLock(directory: location.directory,
                                                    fileName: location.fileName)
                acquired.append(DeviceLaunchLock(fileLock: lock, libraryPath: location.libraryPath,
                                                 deviceID: location.deviceID))
            }
            return acquired
        } catch {
            acquired.reversed().forEach { $0.release() }
            throw error
        }
    }

    public func release() { fileLock.release() }

    func assertHeld(for paths: DevicePaths) throws {
        let location = try Self.lockLocation(for: paths)
        guard location.libraryPath == libraryPath, location.deviceID == deviceID,
              location.lockPath == fileLock.path else {
            throw MirageError.invalid("Device launch lock belongs to a different library or device")
        }
        try fileLock.assertHeld()
    }

    func assertHeld(library: MirageLibrary, deviceID: UUID) throws {
        let root = try Self.canonicalDirectory(library.devicesDirectory)
        guard root.deletingLastPathComponent().path == libraryPath,
              deviceID == self.deviceID,
              fileLock.path == root.appendingPathComponent(".\(deviceID.uuidString).launch.lock").path else {
            throw MirageError.invalid("Device launch lock belongs to a different library or device")
        }
        try fileLock.assertHeld()
    }

    deinit { release() }

    private struct Location {
        let directory: URL
        let fileName: String
        let lockPath: String
        let libraryPath: String
        let deviceID: UUID
    }

    private static func lockLocation(for paths: DevicePaths) throws -> Location {
        let canonicalDevice = paths.root.standardizedFileURL.resolvingSymlinksInPath()
        guard let id = UUID(uuidString: canonicalDevice.lastPathComponent),
              canonicalDevice.deletingLastPathComponent().lastPathComponent == "Devices" else {
            throw MirageError.invalid("Device path is not inside a library Devices directory")
        }
        let directory = try canonicalDirectory(canonicalDevice.deletingLastPathComponent())
        let libraryPath = try canonicalDirectory(directory.deletingLastPathComponent()).path
        let fileName = ".\(id.uuidString).launch.lock"
        return Location(directory: directory, fileName: fileName,
                        lockPath: directory.appendingPathComponent(fileName).path,
                        libraryPath: libraryPath, deviceID: id)
    }

    private static func canonicalDirectory(_ url: URL) throws -> URL {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.isFileURL, canonical.path.hasPrefix("/") else {
            throw MirageError.invalid("Launch lock directory is not an absolute file URL")
        }
        return canonical
    }
}

/// Stable per-profile serialization. Profile-only writers acquire this lock
/// without requesting a device lock, preserving the global device → profile
/// order for operations that need both.
public final class ProfileLaunchLock: @unchecked Sendable {
    private let fileLock: StableLaunchFileLock
    private let libraryPath: String
    private let profileID: String

    private init(fileLock: StableLaunchFileLock, libraryPath: String, profileID: String) {
        self.fileLock = fileLock
        self.libraryPath = libraryPath
        self.profileID = profileID
    }

    public static func acquire(library: MirageLibrary, profileID: String) throws -> ProfileLaunchLock {
        let location = try lockLocation(library: library, profileID: profileID)
        let lock = try StableLaunchFileLock(directory: location.directory, fileName: location.fileName)
        return ProfileLaunchLock(fileLock: lock, libraryPath: location.libraryPath,
                                 profileID: profileID)
    }

    public static func acquireOrdered(for requests: [(MirageLibrary, String)]) throws -> [ProfileLaunchLock] {
        let locations = try requests.map { try lockLocation(library: $0.0, profileID: $0.1) }
        var unique: [String: Location] = [:]
        for location in locations {
            if let existing = unique[location.lockPath] {
                guard existing.libraryPath == location.libraryPath,
                      existing.profileID == location.profileID else {
                    throw MirageError.invalid("Conflicting requests share a profile launch lock path")
                }
            } else {
                unique[location.lockPath] = location
            }
        }
        let ordered = unique.values.sorted { $0.lockPath < $1.lockPath }
        var acquired: [ProfileLaunchLock] = []
        do {
            for location in ordered {
                let lock = try StableLaunchFileLock(directory: location.directory,
                                                    fileName: location.fileName)
                acquired.append(ProfileLaunchLock(fileLock: lock, libraryPath: location.libraryPath,
                                                  profileID: location.profileID))
            }
            return acquired
        } catch {
            acquired.reversed().forEach { $0.release() }
            throw error
        }
    }

    public func release() { fileLock.release() }

    func assertHeld(library: MirageLibrary, profileID: String) throws {
        let location = try Self.lockLocation(library: library, profileID: profileID)
        guard location.libraryPath == libraryPath, profileID == self.profileID,
              location.lockPath == fileLock.path else {
            throw MirageError.invalid("Profile launch lock belongs to a different library or profile")
        }
        try fileLock.assertHeld()
    }

    deinit { release() }

    private struct Location {
        let directory: URL
        let fileName: String
        let lockPath: String
        let libraryPath: String
        let profileID: String
    }

    private static func lockLocation(library: MirageLibrary, profileID: String) throws -> Location {
        guard !profileID.isEmpty,
              profileID != ".", profileID != "..",
              profileID.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else {
            throw MirageError.invalid("Invalid profile ID for launch lock")
        }
        let directory = library.profilesDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDirectory = try StableLaunchFileLock.validateDirectory(directory)
        let libraryPath = canonicalDirectory.deletingLastPathComponent().path
        let fileName = ".\(profileID).launch.lock"
        return Location(directory: canonicalDirectory, fileName: fileName,
                        lockPath: canonicalDirectory.appendingPathComponent(fileName).path,
                        libraryPath: libraryPath, profileID: profileID)
    }
}

/// Owns the open directory and lock descriptors. All path checks are made
/// relative to the opened directory, then revalidated against its pathname.
private final class StableLaunchFileLock {
    private let stateLock = NSLock()
    private let directoryDescriptor: Int32
    let fileDescriptor: Int32
    let path: String
    private let directoryPath: String
    private let fileName: String
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private let fileDevice: dev_t
    private let fileInode: ino_t
    private var released = false

    init(directory: URL, fileName: String) throws {
        let canonical = try Self.validateDirectory(directory)
        guard !fileName.isEmpty, !fileName.contains("/"), fileName != ".", fileName != ".." else {
            throw MirageError.invalid("Launch lock filename must be a single path component")
        }
        let dirFD = Darwin.open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw Self.posixError("open launch lock directory") }
        var openedDirectory = stat()
        var namedDirectory = stat()
        guard fstat(dirFD, &openedDirectory) == 0,
              lstat(canonical.path, &namedDirectory) == 0,
              Self.sameInode(openedDirectory, namedDirectory),
              (openedDirectory.st_mode & S_IFMT) == S_IFDIR else {
            let error = Self.posixError("validate launch lock directory")
            Darwin.close(dirFD)
            throw error
        }

        let fd = fileName.withCString {
            Darwin.openat(dirFD, $0, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            let error = Self.posixError("open launch lock file")
            Darwin.close(dirFD)
            throw error
        }

        do {
            let descriptorFlags = fcntl(fd, F_GETFD)
            guard descriptorFlags >= 0, descriptorFlags & FD_CLOEXEC != 0 else {
                throw Self.posixError("verify close-on-exec for launch lock")
            }
            var openedFile = stat()
            var namedFile = stat()
            guard fstat(fd, &openedFile) == 0,
                  fileName.withCString({ fstatat(dirFD, $0, &namedFile, AT_SYMLINK_NOFOLLOW) }) == 0,
                  Self.sameInode(openedFile, namedFile),
                  (openedFile.st_mode & S_IFMT) == S_IFREG,
                  openedFile.st_uid == geteuid(),
                  openedFile.st_mode & mode_t(0o022) == 0 else {
                throw MirageError.io("Launch lock must be a private, user-owned regular file")
            }
            guard mirageFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw Self.posixError("acquire launch lock")
            }
            guard fileName.withCString({ fstatat(dirFD, $0, &namedFile, AT_SYMLINK_NOFOLLOW) }) == 0,
                  Self.sameInode(openedFile, namedFile) else {
                throw MirageError.io("Launch lock pathname changed during acquisition")
            }
            directoryDescriptor = dirFD
            fileDescriptor = fd
            path = canonical.appendingPathComponent(fileName).path
            directoryPath = canonical.path
            self.fileName = fileName
            directoryDevice = openedDirectory.st_dev
            directoryInode = openedDirectory.st_ino
            fileDevice = openedFile.st_dev
            fileInode = openedFile.st_ino
        } catch {
            Darwin.close(fd)
            Darwin.close(dirFD)
            throw error
        }
    }

    fileprivate static func validateDirectory(_ directory: URL) throws -> URL {
        let canonical = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.isFileURL, canonical.path.hasPrefix("/") else {
            throw MirageError.invalid("Launch lock directory must be an absolute file URL")
        }
        var openedPath = stat()
        guard lstat(canonical.path, &openedPath) == 0,
              (openedPath.st_mode & S_IFMT) == S_IFDIR else {
            throw posixError("validate canonical launch lock directory")
        }
        return canonical
    }

    func assertHeld() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !released else { throw MirageError.invalid("Launch lock token has been released") }
        var openedDirectory = stat()
        var namedDirectory = stat()
        var openedFile = stat()
        var namedFile = stat()
        guard fstat(directoryDescriptor, &openedDirectory) == 0,
              lstat(directoryPath, &namedDirectory) == 0,
              Self.sameInode(openedDirectory, namedDirectory),
              openedDirectory.st_dev == directoryDevice, openedDirectory.st_ino == directoryInode,
              fstat(fileDescriptor, &openedFile) == 0,
              fileName.withCString({ fstatat(directoryDescriptor, $0, &namedFile, AT_SYMLINK_NOFOLLOW) }) == 0,
              Self.sameInode(openedFile, namedFile),
              openedFile.st_dev == fileDevice, openedFile.st_ino == fileInode,
              (namedFile.st_mode & S_IFMT) == S_IFREG,
              namedFile.st_uid == geteuid(), namedFile.st_mode & mode_t(0o022) == 0 else {
            throw MirageError.io("Launch lock pathname or inode no longer matches its token")
        }
    }

    func release() {
        stateLock.lock()
        guard !released else {
            stateLock.unlock()
            return
        }
        released = true
        Darwin.close(fileDescriptor)
        Darwin.close(directoryDescriptor)
        stateLock.unlock()
    }

    private static func sameInode(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func posixError(_ operation: String) -> MirageError {
        MirageError.io("\(operation): \(String(cString: strerror(errno)))")
    }
}
#else
/// Windows does not provide Darwin flock semantics. Keep the type available
/// to shared callers, but fail closed rather than silently running unlocked.
public final class DeviceLaunchLock: @unchecked Sendable {
    public static func acquire(for paths: DevicePaths) throws -> DeviceLaunchLock {
        throw MirageError.invalid("Cross-process device locks are unavailable on this platform")
    }
    public static func acquireOrdered(for paths: [DevicePaths]) throws -> [DeviceLaunchLock] {
        throw MirageError.invalid("Cross-process device locks are unavailable on this platform")
    }
    public func release() {}
    func assertHeld(for paths: DevicePaths) throws {
        throw MirageError.invalid("Cross-process device locks are unavailable on this platform")
    }
    func assertHeld(library: MirageLibrary, deviceID: UUID) throws {
        throw MirageError.invalid("Cross-process device locks are unavailable on this platform")
    }
}

public final class ProfileLaunchLock: @unchecked Sendable {
    public static func acquire(library: MirageLibrary, profileID: String) throws -> ProfileLaunchLock {
        throw MirageError.invalid("Cross-process profile locks are unavailable on this platform")
    }
    public static func acquireOrdered(for requests: [(MirageLibrary, String)]) throws -> [ProfileLaunchLock] {
        throw MirageError.invalid("Cross-process profile locks are unavailable on this platform")
    }
    public func release() {}
    func assertHeld(library: MirageLibrary, profileID: String) throws {
        throw MirageError.invalid("Cross-process profile locks are unavailable on this platform")
    }
}
#endif
