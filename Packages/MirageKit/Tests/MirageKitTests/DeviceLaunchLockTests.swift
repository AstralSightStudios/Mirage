import Foundation
import Testing
@testable import MirageKit

#if canImport(Darwin)
import Darwin

private struct LaunchLockFixture {
    let root: URL
    let library: MirageLibrary
    let device: VirtualDevice
    let paths: DevicePaths

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirage-launch-lock-\(UUID().uuidString)", isDirectory: true)
        library = try MirageLibrary(root: root.appendingPathComponent("Library", isDirectory: true))
        let id = UUID()
        device = VirtualDevice(id: id, name: "Lock fixture", profileID: "lock-test",
                               firmwareID: "lock-firmware",
                               identity: FactoryIdentity(did: "1", serial: "LOCK", bluetoothAddress: "02:00:00:00:00:01"),
                               binding: BindInfo(bound: false, authKey: "", userID: "", beaconKey: "",
                                                 irKey: "", seqnum: ""),
                               options: RuntimeOptions(shell: false, bluetoothBridge: false))
        paths = library.paths(for: device)
    }

    func close() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func launchLockChild(mode: String, lockRoot: URL, profileID: String? = nil,
                             ready: URL, signal: URL) throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    let lockPath: String
    if let profileID {
        lockPath = lockRoot.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(".\(profileID).launch.lock").path
    } else {
        lockPath = lockRoot.deletingLastPathComponent()
            .appendingPathComponent(".\(lockRoot.lastPathComponent).launch.lock").path
    }
    let script = #"""
    import fcntl, os, pathlib, sys, time
    lock_path, ready_path, signal_path, mode = sys.argv[1:5]
    if mode == "device-acquire-after-signal":
        while not pathlib.Path(signal_path).exists():
            time.sleep(0.01)
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    pathlib.Path(ready_path).write_bytes(b"ready")
    if mode.endswith("-hold"):
        while not pathlib.Path(signal_path).exists():
            time.sleep(0.01)
    os.close(fd)
    """#
    child.arguments = ["-c", script, lockPath, ready.path, signal.path, mode]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    return child
}

private func waitForFile(_ url: URL, child: Process, timeout: TimeInterval = 5) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        if !child.isRunning { return false }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return false
}

private func leaveSignal(_ url: URL) throws {
    try Data([1]).write(to: url, options: .atomic)
}

private func rejects<T>(_ body: () throws -> T) -> Bool {
    do {
        _ = try body()
        return false
    } catch {
        return true
    }
}

@Test func deviceLaunchLockRejectsConcurrentProcessAndUsesStableLibraryPath() throws {
    let fixture = try LaunchLockFixture()
    defer { fixture.close() }

    let expected = fixture.library.devicesDirectory
        .resolvingSymlinksInPath()
        .appendingPathComponent(".\(fixture.device.id.uuidString).launch.lock")
    #expect(fixture.paths.launchLock.resolvingSymlinksInPath().path == expected.path)

    let token = try DeviceLaunchLock.acquire(for: fixture.paths)
    let flags = fcntl(token.fileDescriptor, F_GETFD)
    #expect(flags >= 0)
    #expect(flags & FD_CLOEXEC != 0)

    var before = stat()
    #expect(fstat(token.fileDescriptor, &before) == 0)
    token.release()
    let ready = fixture.root.appendingPathComponent("device-ready")
    let release = fixture.root.appendingPathComponent("device-release")
    let child = try launchLockChild(mode: "device-hold", lockRoot: fixture.paths.root,
                                    ready: ready, signal: release)
    defer {
        if child.isRunning {
            try? leaveSignal(release)
            child.terminate()
        }
        child.waitUntilExit()
    }
    #expect(waitForFile(ready, child: child))

    var busyRejected = false
    do {
        _ = try DeviceLaunchLock.acquire(for: fixture.paths)
    } catch {
        busyRejected = true
    }
    #expect(busyRejected)

    try leaveSignal(release)
    child.waitUntilExit()
    #expect(child.terminationStatus == 0)

    let reacquired = try DeviceLaunchLock.acquire(for: fixture.paths)
    var after = stat()
    #expect(fstat(reacquired.fileDescriptor, &after) == 0)
    #expect(before.st_dev == after.st_dev)
    #expect(before.st_ino == after.st_ino)

    let a = DevicePaths(root: fixture.library.deviceDirectory(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                        shortID: "a")
    let b = DevicePaths(root: fixture.library.deviceDirectory(UUID(uuidString: "ffffffff-ffff-ffff-ffff-ffffffffffff")!),
                        shortID: "b")
    let duplicateRejected = rejects { try DeviceLaunchLock.acquireOrdered(for: [a, a]) }
    #expect(duplicateRejected)
    #expect(!FileManager.default.fileExists(atPath: a.launchLock.path))

    let heldB = try DeviceLaunchLock.acquire(for: b)
    #expect(rejects { try DeviceLaunchLock.acquireOrdered(for: [b, a]) })
    let aAfterPartialFailure = try DeviceLaunchLock.acquire(for: a)
    aAfterPartialFailure.release()
    heldB.release()
    let reverseOrder = try DeviceLaunchLock.acquireOrdered(for: [b, a])
    #expect(reverseOrder.count == 2)
    reverseOrder.reversed().forEach { $0.release() }

    let inheritedReady = fixture.root.appendingPathComponent("exec-ready")
    let go = fixture.root.appendingPathComponent("exec-go")
    let execChild = try launchLockChild(mode: "device-acquire-after-signal", lockRoot: fixture.paths.root,
                                        ready: inheritedReady, signal: go)
    reacquired.release()
    try leaveSignal(go)
    defer { execChild.waitUntilExit() }
    #expect(waitForFile(inheritedReady, child: execChild))
    execChild.waitUntilExit()
    #expect(execChild.terminationStatus == 0)
}

@Test func profileLaunchLockSerializesProfileSavesWithStart() throws {
    let fixture = try LaunchLockFixture()
    defer { fixture.close() }
    var profile = try #require(DeviceProfile.builtins.first)
    profile.id = "launch-lock-profile"
    profile.name = "Launch lock profile"

    let ready = fixture.root.appendingPathComponent("profile-ready")
    let release = fixture.root.appendingPathComponent("profile-release")
    let child = try launchLockChild(mode: "profile-hold", lockRoot: fixture.library.root,
                                    profileID: profile.id, ready: ready, signal: release)
    defer {
        if child.isRunning {
            try? leaveSignal(release)
            child.terminate()
        }
        child.waitUntilExit()
    }
    #expect(waitForFile(ready, child: child))

    let profileURL = fixture.library.profilesDirectory.appendingPathComponent("\(profile.id).json")
    #expect(!FileManager.default.fileExists(atPath: profileURL.path))
    #expect(rejects { try fixture.library.saveProfile(profile) })
    #expect(!FileManager.default.fileExists(atPath: profileURL.path))

    try leaveSignal(release)
    child.waitUntilExit()
    #expect(child.terminationStatus == 0)
    try fixture.library.saveProfile(profile)
    #expect(FileManager.default.fileExists(atPath: profileURL.path))
}

@Test func deviceMetadataWritesRequireMatchingLaunchLock() throws {
    let fixture = try LaunchLockFixture()
    defer { fixture.close() }
    let original = fixture.device
    let token = try DeviceLaunchLock.acquire(for: fixture.paths)
    try FileManager.default.createDirectory(at: fixture.paths.root, withIntermediateDirectories: true)
    try Data("{malformed".utf8).write(to: fixture.paths.runtimeFile)
    #expect(rejects {
        try RuntimeOwnerGate.requireInactive(library: fixture.library, device: original,
                                              whileHolding: token)
    })
    try FileManager.default.removeItem(at: fixture.paths.runtimeFile)

    try fixture.library.saveDevice(original, whileHolding: token)
    let metadata = fixture.paths.root.appendingPathComponent("device.json")
    let originalBytes = try Data(contentsOf: metadata)

    try Data("{malformed".utf8).write(to: fixture.paths.runtimeFile)
    let deleteRejected = rejects {
        try fixture.library.deleteDevice(original.id, whileHolding: token)
    }
    #expect(deleteRejected)
    #expect(FileManager.default.fileExists(atPath: metadata.path))
    if FileManager.default.fileExists(atPath: metadata.path) {
        #expect(try Data(contentsOf: metadata) == originalBytes)
    }
    try FileManager.default.removeItem(at: fixture.paths.runtimeFile)

    var changed = original
    changed.name = "updated"
    let otherPaths = DevicePaths(root: fixture.library.deviceDirectory(UUID()), shortID: "other")
    let otherToken = try DeviceLaunchLock.acquire(for: otherPaths)
    #expect(rejects { try fixture.library.saveDevice(changed, whileHolding: otherToken) })
    #expect(try Data(contentsOf: metadata) == originalBytes)
    otherToken.release()

    token.release()
    #expect(rejects { try fixture.library.saveDevice(changed, whileHolding: token) })
    #expect(try Data(contentsOf: metadata) == originalBytes)

    let stale = try DeviceLaunchLock.acquire(for: fixture.paths)
    try FileManager.default.removeItem(at: fixture.paths.launchLock)
    try FileManager.default.createSymbolicLink(at: fixture.paths.launchLock, withDestinationURL: otherPaths.launchLock)
    #expect(rejects { try fixture.library.saveDevice(changed, whileHolding: stale) })
    #expect(try Data(contentsOf: metadata) == originalBytes)
    stale.release()
    try FileManager.default.removeItem(at: fixture.paths.launchLock)
}

@Test func multiDeviceLockAcquisitionIsOrderIndependentAndReleasesPartialSetOnContention() throws {
    let fixture = try LaunchLockFixture()
    defer { fixture.close() }
    let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let secondID = UUID(uuidString: "ffffffff-ffff-ffff-ffff-ffffffffffff")!
    let first = DevicePaths(root: fixture.library.deviceDirectory(firstID), shortID: "first")
    let second = DevicePaths(root: fixture.library.deviceDirectory(secondID), shortID: "second")

    let heldSecond = try DeviceLaunchLock.acquire(for: second)
    #expect(rejects { try DeviceLaunchLock.acquireOrdered(for: [first, second]) })
    let firstAfterPartialFailure = try DeviceLaunchLock.acquire(for: first)
    firstAfterPartialFailure.release()
    heldSecond.release()

    let forward = try DeviceLaunchLock.acquireOrdered(for: [first, second])
    #expect(forward.count == 2)
    forward.reversed().forEach { $0.release() }
    let reverse = try DeviceLaunchLock.acquireOrdered(for: [second, first])
    #expect(reverse.count == 2)
    reverse.reversed().forEach { $0.release() }
}

#endif
