import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

#if canImport(Darwin) || canImport(Glibc)
@_silgen_name("flock")
private func mirageFlock(_ descriptor: Int32, _ operation: Int32) -> Int32
#endif

#if canImport(Darwin) || canImport(Glibc) || os(Windows)
private func lockPathKey(_ path: String) -> String {
    #if os(Windows)
    path.lowercased()
    #else
    path
    #endif
}

/// A process-shared, non-blocking lock for one library device's lifecycle and
/// backing-image operations. The lock file is permanent: removing or replacing
/// it would allow two processes to lock different inodes for the same device.
public final class DeviceLaunchLock: @unchecked Sendable {
    private let fileLock: StableLaunchFileLock
    private let libraryPath: String
    private let deviceID: Foundation.UUID

    #if canImport(Darwin)
    var fileDescriptor: Int32 { fileLock.fileDescriptor }
    #endif

    private init(fileLock: StableLaunchFileLock, libraryPath: String, deviceID: Foundation.UUID) {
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
        let ordered = locations.sorted { lockPathKey($0.lockPath) < lockPathKey($1.lockPath) }
        guard Set(ordered.map { lockPathKey($0.lockPath) }).count == ordered.count else {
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
        guard lockPathKey(location.libraryPath) == lockPathKey(libraryPath),
              location.deviceID == deviceID,
              lockPathKey(location.lockPath) == lockPathKey(fileLock.path) else {
            throw MirageError.invalid("Device launch lock belongs to a different library or device")
        }
        try fileLock.assertHeld()
    }

    func assertHeld(library: MirageLibrary, deviceID: Foundation.UUID) throws {
        let root = try Self.canonicalDirectory(library.devicesDirectory)
        let expectedPath = root.appendingPathComponent(".\(deviceID.uuidString).launch.lock").path
        guard lockPathKey(root.deletingLastPathComponent().path) == lockPathKey(libraryPath),
              deviceID == self.deviceID,
              lockPathKey(fileLock.path) == lockPathKey(expectedPath) else {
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
        let deviceID: Foundation.UUID
    }

    private static func lockLocation(for paths: DevicePaths) throws -> Location {
        let canonicalDevice = paths.root.standardizedFileURL.resolvingSymlinksInPath()
        guard let id = Foundation.UUID(uuidString: canonicalDevice.lastPathComponent),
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
        guard canonical.isFileURL, isAbsoluteHostPath(canonical.path) else {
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
            let key = lockPathKey(location.lockPath)
            if let existing = unique[key] {
                guard lockPathKey(existing.libraryPath) == lockPathKey(location.libraryPath),
                      existing.profileID == location.profileID else {
                    throw MirageError.invalid("Conflicting requests share a profile launch lock path")
                }
            } else {
                unique[key] = location
            }
        }
        let ordered = unique.values.sorted { lockPathKey($0.lockPath) < lockPathKey($1.lockPath) }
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
        guard lockPathKey(location.libraryPath) == lockPathKey(libraryPath),
              profileID == self.profileID,
              lockPathKey(location.lockPath) == lockPathKey(fileLock.path) else {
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

#if canImport(Darwin)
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
#elseif canImport(Glibc)
private final class StableLaunchFileLock {
    private let stateLock = NSLock()
    let fileDescriptor: Int32
    let path: String
    private let fileDevice: dev_t
    private let fileInode: ino_t
    private var released = false

    init(directory: URL, fileName: String) throws {
        let canonical = try Self.validateDirectory(directory)
        guard !fileName.isEmpty, !fileName.contains("/"), fileName != ".", fileName != ".." else {
            throw MirageError.invalid("Launch lock filename must be a single path component")
        }
        let lockPath = canonical.appendingPathComponent(fileName).path
        let fd = Glibc.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw Self.posixError("open launch lock file")
        }
        do {
            var openedFile = stat()
            var namedFile = stat()
            guard fstat(fd, &openedFile) == 0,
                  lstat(lockPath, &namedFile) == 0,
                  openedFile.st_dev == namedFile.st_dev,
                  openedFile.st_ino == namedFile.st_ino,
                  (openedFile.st_mode & S_IFMT) == S_IFREG,
                  openedFile.st_uid == geteuid(),
                  openedFile.st_mode & mode_t(0o022) == 0 else {
                throw MirageError.io("Launch lock must be a private, user-owned regular file")
            }
            guard mirageFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw Self.posixError("acquire launch lock")
            }
            guard lstat(lockPath, &namedFile) == 0,
                  openedFile.st_dev == namedFile.st_dev,
                  openedFile.st_ino == namedFile.st_ino else {
                throw MirageError.io("Launch lock pathname changed during acquisition")
            }
            fileDescriptor = fd
            path = lockPath
            fileDevice = openedFile.st_dev
            fileInode = openedFile.st_ino
        } catch {
            Glibc.close(fd)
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
        var openedFile = stat()
        var namedFile = stat()
        guard fstat(fileDescriptor, &openedFile) == 0,
              lstat(path, &namedFile) == 0,
              openedFile.st_dev == namedFile.st_dev, openedFile.st_ino == namedFile.st_ino,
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
        Glibc.close(fileDescriptor)
        stateLock.unlock()
    }

    private static func posixError(_ operation: String) -> MirageError {
        MirageError.io("\(operation): \(String(cString: strerror(errno)))")
    }
}
#elseif os(Windows)
private final class StableLaunchFileLock {
    private let stateLock = NSLock()
    private let handle: HANDLE
    let path: String
    private var released = false

    init(directory: URL, fileName: String) throws {
        let canonical = try Self.validateDirectory(directory)
        guard !fileName.isEmpty, !fileName.contains("/"), !fileName.contains("\\"),
              fileName != ".", fileName != ".." else {
            throw MirageError.invalid("Launch lock filename must be a single path component")
        }
        let lockURL = canonical.appendingPathComponent(fileName)
        let nativePath = windowsFilePath(lockURL)
        let opened = nativePath.withCString(encodedAs: UTF16.self) { wpath in
            CreateFileW(wpath,
                        DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                        DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                        nil,
                        DWORD(OPEN_ALWAYS),
                        DWORD(FILE_ATTRIBUTE_NORMAL),
                        nil)
        }
        guard let handle = opened, handle != INVALID_HANDLE_VALUE else {
            throw MirageError.io("Cannot open launch lock file (Win32 error \(GetLastError()))")
        }
        var overlapped = OVERLAPPED()
        let locked = LockFileEx(handle,
                                DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY),
                                0, 1, 0, &overlapped)
        guard locked else {
            let err = GetLastError()
            CloseHandle(handle)
            throw MirageError.io("Cannot acquire launch lock (Win32 error \(err))")
        }
        self.handle = handle
        self.path = lockURL.path
    }

    fileprivate static func validateDirectory(_ directory: URL) throws -> URL {
        let canonical = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.isFileURL, isAbsoluteHostPath(canonical.path) else {
            throw MirageError.invalid("Launch lock directory must be an absolute file URL")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDir),
              isDir.boolValue else {
            try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
            return canonical
        }
        return canonical
    }

    func assertHeld() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !released else { throw MirageError.invalid("Launch lock token has been released") }
    }

    func release() {
        stateLock.lock()
        guard !released else {
            stateLock.unlock()
            return
        }
        released = true
        var overlapped = OVERLAPPED()
        _ = UnlockFileEx(handle, 0, 1, 0, &overlapped)
        CloseHandle(handle)
        stateLock.unlock()
    }

    deinit { release() }
}
#endif
#else
/// Non-Darwin/Windows platforms do not provide flock semantics yet. Keep the type available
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
    func assertHeld(library: MirageLibrary, deviceID: Foundation.UUID) throws {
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
