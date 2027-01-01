import Foundation
import Observation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

struct LifecycleOperations: Sendable {
    let isAlive: @Sendable (Int32) -> Bool
    let terminate: @Sendable (Int32) -> Void
    let forceKill: @Sendable (Int32) -> Void
    let sleep: @Sendable (TimeInterval) async -> Void

    static let live = LifecycleOperations(
        isAlive: { HostProcess.isAlive($0) },
        terminate: { HostProcess.terminate($0) },
        forceKill: { HostProcess.forceKill($0) },
        sleep: { interval in
            let nanoseconds = UInt64(max(0, min(interval, 60)) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    )
}

struct ShutdownWaits: Sendable {
    let qmpQuit: TimeInterval
    let gracefulExit: TimeInterval
    let afterTerminate: TimeInterval
    let afterForceKill: TimeInterval

    static let production = ShutdownWaits(qmpQuit: 10, gracefulExit: 10,
                                          afterTerminate: 3, afterForceKill: 3)
}

/// A running (or startable) emulator for one device: the QEMU process and
/// its QMP, VNC, console and gdbstub connections.
///
/// QEMU outlives the process that started it, so a session can attach to an
/// emulator that `miragectl` or an earlier Mirage started (runtime.json).
@MainActor
@Observable
public final class DeviceSession {
    public enum State: Equatable, Sendable {
        case stopped
        case launching
        case injectingShell
        case running
        case paused
        case stopping

        public var isActive: Bool { self != .stopped }

        public var title: String {
            switch self {
            case .stopped: return "Shut Down"
            case .launching: return "Starting"
            case .injectingShell: return "Booting"
            case .running: return "Booted"
            case .paused: return "Paused"
            case .stopping: return "Shutting Down"
            }
        }
    }

    public enum ShellStatus: Equatable, Sendable {
        case disabled
        case injecting
        case ready(pid: Int)
        case failed(String)
        case unavailable
    }

    public let deviceID: UUID
    public let library: MirageLibrary
    public private(set) var state: State = .stopped
    public private(set) var shell: ShellStatus = .disabled
    public private(set) var lastError: String?
    public private(set) var bluetoothPort: Int?
    public private(set) var startedAt: Date?
    public private(set) var pid: Int32?
    public private(set) var screenSize: CGSize?
    public private(set) var commandLine: String?
    public private(set) var exitStatus: Int32?
    public private(set) var consoleConnected = false
    /// The emulated battery while running (read from QEMU on attach).
    public private(set) var battery: BatteryState?

    @ObservationIgnored private var qmp: QMPClient?
    @ObservationIgnored private var vnc: VNCClient?
    @ObservationIgnored private var console: ConsoleConnection?
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var exitWatch: HostProcess.ExitWatch?
    @ObservationIgnored private var endpoints: DeviceEndpoints?
    @ObservationIgnored private var launchID: UUID?
    @ObservationIgnored private var bootTask: Task<Void, Never>?
    @ObservationIgnored public private(set) var consoleHistory = ByteRing(capacity: 2 << 20)
    @ObservationIgnored private var consoleObservers: [UUID: (Data) -> Void] = [:]
    @ObservationIgnored private var frameObservers: [UUID: (VNCClient.Frame) -> Void] = [:]
    @ObservationIgnored public private(set) var latestFrame: VNCClient.Frame?
    @ObservationIgnored private let frameMailbox = FrameMailbox()
    @ObservationIgnored private var userStopped = false
    @ObservationIgnored private var connectionDevice: VirtualDevice?
    @ObservationIgnored private var launchInProgress = false
    @ObservationIgnored private var processExitedDuringLaunch = false
    @ObservationIgnored private var shutdownOwnsCleanup = false
    @ObservationIgnored private let lifecycleOperations: LifecycleOperations
    @ObservationIgnored private let shutdownWaits: ShutdownWaits

    static var nshPlans: [String: NSHInjector.Plan] = [:]

    public convenience init(deviceID: UUID, library: MirageLibrary) {
        self.init(deviceID: deviceID, library: library,
                  lifecycleOperations: .live, shutdownWaits: .production)
    }

    init(deviceID: UUID, library: MirageLibrary,
         lifecycleOperations: LifecycleOperations, shutdownWaits: ShutdownWaits) {
        self.deviceID = deviceID
        self.library = library
        self.lifecycleOperations = lifecycleOperations
        self.shutdownWaits = shutdownWaits
    }

    #if DEBUG
    var launchIDForTesting: UUID? { launchID }

    func cleanupExitedOwnerForTesting(pid: Int32, launchID: UUID) async {
        await cleanupExitedOwner(pid: pid, launchID: launchID)
    }

    func installRuntimeForTesting(pid: Int32, launchID: UUID,
                                  endpoints: DeviceEndpoints, qmp: QMPClient? = nil) {
        self.pid = pid
        self.launchID = launchID
        self.endpoints = endpoints
        self.qmp = qmp
        state = .running
    }
    #endif

    public var device: VirtualDevice? { library.device(deviceID) }

    // MARK: Observers

    @discardableResult
    public func observeConsole(replay: Bool = true, _ handler: @escaping (Data) -> Void) -> UUID {
        let id = UUID()
        consoleObservers[id] = handler
        if replay, !consoleHistory.data.isEmpty { handler(consoleHistory.data) }
        return id
    }

    @discardableResult
    public func observeFrames(_ handler: @escaping (VNCClient.Frame) -> Void) -> UUID {
        let id = UUID()
        frameObservers[id] = handler
        if let f = latestFrame { handler(f) }
        return id
    }

    public func removeObserver(_ id: UUID) {
        consoleObservers[id] = nil
        frameObservers[id] = nil
    }

    // MARK: Lifecycle

    /// Boots the device. Returns once QEMU runs; the shell is injected and
    /// the screen attached in the background.
    public func start(qemu: URL? = nil, shellOverride: Bool? = nil,
                      requiredStorage: DeviceStorage.VerificationRequirements? = nil) async throws {
        guard state == .stopped else { return }
        // A CLI or another window may have booted it since this session opened.
        if await attachIfRunning() { return }
        let stablePaths = DevicePaths(root: library.deviceDirectory(deviceID),
                                      shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let deviceLock = try DeviceLaunchLock.acquire(for: stablePaths)
        defer { deviceLock.release() }
        guard let initialDevice = library.device(deviceID) else { throw MirageError.notFound("Device not found") }
        let profileLock = try ProfileLaunchLock.acquire(library: library, profileID: initialDevice.profileID)
        defer { profileLock.release() }
        guard let device = library.device(deviceID) else { throw MirageError.notFound("Device not found") }
        guard device.profileID == initialDevice.profileID else {
            throw MirageError.invalid("Device profile changed while acquiring its launch locks")
        }
        guard let profile = library.profile(device.profileID) else {
            throw MirageError.notFound("Device profile \(device.profileID) does not exist")
        }
        guard let firmware = library.firmware(device.firmwareID) else {
            throw MirageError.notFound("Firmware \(device.firmwareID) is not in the library")
        }
        guard let qemuURL = qemu ?? QEMULocator.locate() else {
            throw MirageError.notFound("qemu-system-arm not found. Build the qemu-miwear submodule (make qemu) or choose a QEMU binary in Settings.")
        }
        let requiresEvidence = firmware.product == "miwear.watch.q64gl" || profile.qemuBoard == "q64gl"
        guard !requiresEvidence || requiredStorage != nil else {
            throw MirageError.invalid("Q64GL boot requires parser-verified hardware and storage evidence")
        }
        try RuntimeOwnerGate.requireInactive(library: library, device: device, whileHolding: deviceLock)
        if let requiredStorage {
            guard requiredStorage.expectedProfile == profile,
                  requiredStorage.contentFirmwareID == firmware.id else {
                throw MirageError.invalid("Verified storage evidence does not match the current firmware and profile")
            }
            let result = try DeviceStorage(library: library).verifyExistingImages(
                of: device, currentProfile: profile, requirements: requiredStorage,
                whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock)
            guard result == .verified else {
                throw MirageError.invalid("Verified backing images are required before launch")
            }
        }
        lastError = nil
        exitStatus = nil
        userStopped = false
        state = .launching
        launchInProgress = true
        processExitedDuringLaunch = false
        var launchedID: UUID?
        var launchedPID: Int32?
        do {
            let plan = try LaunchPlan.make(device: device, profile: profile, firmware: firmware,
                                           library: library, qemu: qemuURL, shellOverride: shellOverride)
            try removeDeadRuntimeOwner(paths: plan.paths, whileHolding: deviceLock)
            try prepareDirectories(plan.paths)
            var nsh: NSHInjector.Plan?
            if plan.shell {
                shell = .injecting
                nsh = try? await nshPlan(for: firmware, image: plan.firmwareImage)
                if nsh == nil { shell = .unavailable }
            } else {
                shell = .disabled
            }
            let ownerID = UUID()
            launchedID = ownerID
            try launch(plan, launchID: ownerID)
            launchedPID = pid
            connectionDevice = device

            guard let processID = pid else { throw MirageError.process("QEMU did not report a process id") }
            let ready = try await awaitRequiredEndpoints(plan, pid: processID)
            guard let launchedPID, HostProcess.isAlive(launchedPID), !processExitedDuringLaunch else {
                throw MirageError.process("QEMU exited before all required endpoints became ready")
            }
            adoptQMP(ready.qmp)
            installConsole(ready.console)
            installScreen(ready.vnc)
            var d = device
            d.lastBootedAt = Date()
            if let port = plan.bluetoothPort { d.options.bluetoothPort = port }
            if let shellOverride { d.options.shell = shellOverride }
            try library.saveDevice(d, whileHolding: deviceLock)
            if plan.shell {
                state = .injectingShell
                if let nsh {
                    let ownerPID = processID
                    bootTask = Task { [weak self] in
                        await self?.injectShell(nsh, plan: plan, ownerPID: ownerPID, launchID: ownerID)
                    }
                } else {
                    _ = try await ready.qmp.execute("cont")
                    state = .running
                }
            } else {
                state = .running
            }
            guard HostProcess.isAlive(launchedPID), !processExitedDuringLaunch else {
                throw MirageError.process("QEMU exited before startup committed")
            }
            launchInProgress = false
        } catch {
            lastError = error.localizedDescription
            do {
                if let ownerPID = launchedPID ?? pid, let launchedID {
                    try await stopFailedLaunch(pid: ownerPID, launchID: launchedID,
                                               paths: stablePaths, endpoints: endpoints,
                                               whileHolding: deviceLock)
                }
            } catch {
                launchInProgress = false
                userStopped = true
                state = .stopping
                lastError = error.localizedDescription
                throw error
            }
            launchInProgress = false
            resetRuntimeState()
            throw error
        }
    }

    private func nshPlan(for firmware: Firmware, image: URL) async throws -> NSHInjector.Plan {
        if let p = Self.nshPlans[firmware.id] { return p }
        // the analysis takes a while; keep it next to the firmware
        let cache = library.firmwareDirectory(firmware.id).appendingPathComponent("nsh-plan.json")
        if let d = try? Data(contentsOf: cache), let p = try? JSONDecoder().decode(NSHInjector.Plan.self, from: d) {
            Self.nshPlans[firmware.id] = p
            return p
        }
        let p = try await runBlocking { try NSHInjector.plan(firmware: image) }
        Self.nshPlans[firmware.id] = p
        try? JSONEncoder().encode(p).write(to: cache, options: .atomic)
        return p
    }

    /// Waits for QEMU's monitor; fails with QEMU's own message when it
    /// exits first (bad option, missing image, ...).
    private struct ReadyEndpoints {
        let qmp: QMPClient
        let console: ConsoleConnection
        let vnc: VNCClient
    }

    private func awaitRequiredEndpoints(_ plan: LaunchPlan, pid: Int32) async throws -> ReadyEndpoints {
        let deadline = Date().addingTimeInterval(20)
        var qmp: QMPClient?
        var console: ConsoleConnection?
        var vnc: VNCClient?
        var auxReady = false
        var gdbReady = !plan.shell
        var returnedReady = false
        defer {
            if !returnedReady {
                qmp?.close()
                console?.close()
                vnc?.close()
            }
        }
        while Date() < deadline {
            guard HostProcess.isAlive(pid), !processExitedDuringLaunch else {
                let out = (try? String(contentsOf: plan.paths.stdoutLog, encoding: .utf8)) ?? ""
                let tail = out.split(separator: "\n").suffix(6).joined(separator: "\n")
                throw MirageError.process("QEMU exited during launch\(tail.isEmpty ? "" : ":\n" + tail)")
            }
            if qmp == nil { qmp = try? await QMPClient.connect(plan.endpoints.qmp, timeout: 0.5) }
            if !auxReady, let auxiliary = try? await QMPClient.connect(plan.endpoints.qmpAux, timeout: 0.5) {
                auxiliary.close()
                auxReady = true
            }
            if console == nil { console = try? await ConsoleConnection.connect(plan.endpoints.console, timeout: 0.5) }
            if vnc == nil { vnc = try? await VNCClient.connect(plan.endpoints.vnc, timeout: 0.5, onFrame: makeFrameHandler()) }
            if !gdbReady, let socket = try? await StreamSocket.connect(plan.endpoints.gdb, timeout: 0.5) {
                socket.close()
                gdbReady = true
            }
            if let qmp, let console, let vnc, auxReady, gdbReady {
                returnedReady = true
                return ReadyEndpoints(qmp: qmp, console: console, vnc: vnc)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw MirageError.process("QEMU did not make every required endpoint ready")
    }

    private func prepareDirectories(_ paths: DevicePaths) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.runtime, withIntermediateDirectories: true)
        let knownSockets: Set<String> = ["qmp.sock", "qmp-aux.sock", "vnc.sock", "console.sock", "gdb.sock"]
        for name in try fm.contentsOfDirectory(atPath: paths.runtime.path) where knownSockets.contains(name) {
            let socket = paths.runtime.appendingPathComponent(name)
            #if os(Windows)
            try? fm.removeItem(at: socket)
            #else
            var info = stat()
            guard lstat(socket.path, &info) == 0 else { throw MirageError.io("Cannot inspect stale endpoint \(name)") }
            guard (info.st_mode & S_IFMT) == S_IFSOCK else {
                throw MirageError.invalid("Refusing to remove non-socket runtime path \(name)")
            }
            try fm.removeItem(at: socket)
            #endif
        }
        let previous = paths.logs.appendingPathComponent("Previous Boot", isDirectory: true)
        if fm.fileExists(atPath: previous.path) {
            var suffix = UUID().uuidString.lowercased()
            var retained = paths.logs.appendingPathComponent("Previous Boot-\(suffix)", isDirectory: true)
            while fm.fileExists(atPath: retained.path) {
                suffix = UUID().uuidString.lowercased()
                retained = paths.logs.appendingPathComponent("Previous Boot-\(suffix)", isDirectory: true)
            }
            try fm.moveItem(at: previous, to: retained)
        }
        try fm.createDirectory(at: previous, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: paths.logs.path) where name.hasSuffix(".log") {
            let oldLog = paths.logs.appendingPathComponent(name)
            let newLog = previous.appendingPathComponent(name)
            guard !fm.fileExists(atPath: newLog.path) else {
                throw MirageError.invalid("Refusing to overwrite prior boot log \(name)")
            }
            try fm.moveItem(at: oldLog, to: newLog)
        }
        consoleHistory.clear()
    }

    private func launch(_ plan: LaunchPlan, launchID: UUID) throws {
        let p = Process()
        p.executableURL = plan.executable
        p.arguments = plan.arguments
        p.currentDirectoryURL = plan.workingDirectory
        guard !FileManager.default.fileExists(atPath: plan.paths.stdoutLog.path),
              FileManager.default.createFile(atPath: plan.paths.stdoutLog.path, contents: nil) else {
            throw MirageError.io("Cannot create the current QEMU log without overwriting an existing file")
        }
        let out = try FileHandle(forWritingTo: plan.paths.stdoutLog)
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        try p.run()
        process = p
        pid = p.processIdentifier
        startedAt = Date()
        bluetoothPort = plan.bluetoothPort
        commandLine = plan.commandLine
        endpoints = plan.endpoints
        self.launchID = launchID
        let record = RuntimeRecord(pid: p.processIdentifier, qemu: plan.executable.path, startedAt: Date(),
                                   bluetoothPort: plan.bluetoothPort, shell: plan.shell, commandLine: plan.commandLine,
                                   endpoints: plan.endpoints, launchID: launchID)
        try record.write(to: plan.paths.runtimeFile)
        watchExit(pid: p.processIdentifier, launchID: launchID)
        if !HostProcess.isAlive(p.processIdentifier) { processExitedDuringLaunch = true }
    }

    private func watchExit(pid: Int32, launchID: UUID) {
        exitWatch = HostProcess.watchExit(pid) { [weak self] in
            self?.processExited(pid: pid, launchID: launchID)
        }
    }

    private func processExited(pid exitedPID: Int32, launchID exitedLaunchID: UUID) {
        guard pid == exitedPID, launchID == exitedLaunchID else { return }
        exitWatch?.cancel()
        exitWatch = nil
        if let p = process {
            p.waitUntilExit()
            exitStatus = p.terminationStatus
            if !userStopped, p.terminationStatus != 0 {
                lastError = "QEMU exited with status \(p.terminationStatus); see the device's Logs/stdout.log"
            }
        } else if !userStopped {
            lastError = "QEMU exited"
        }
        if launchInProgress {
            processExitedDuringLaunch = true
            return
        }
        if shutdownOwnsCleanup { return }
        Task { [weak self] in
            await self?.cleanupExitedOwner(pid: exitedPID, launchID: exitedLaunchID)
        }
    }

    private func resetRuntimeState() {
        connectionDevice = nil
        bootTask?.cancel()
        bootTask = nil
        #if os(Windows)
        pendingTouch?.cancel()
        pendingTouch = nil
        touchDown = false
        #endif
        qmp?.close()
        vnc?.close()
        console?.close()
        qmp = nil
        vnc = nil
        console = nil
        if let device, let pid {
            let paths = library.paths(for: device)
            // A different controller may already have started the next boot.
            if RuntimeRecord.read(from: paths.runtimeFile)?.pid == pid {
                try? FileManager.default.removeItem(at: paths.runtimeFile)
                try? FileManager.default.removeItem(at: paths.runtime)
            }
        }
        process = nil
        pid = nil
        launchID = nil
        endpoints = nil
        consoleConnected = false
        battery = nil
        if case .injecting = shell { shell = .unavailable }
        state = .stopped
    }

    /// Orderly shutdown (QEMU writes the NOR images back on exit).
    public func shutdown() async throws {
        guard state.isActive else { return }
        guard let pid, let launchID else {
            throw MirageError.process("Active session has no verified QEMU owner")
        }
        let paths = DevicePaths(root: library.deviceDirectory(deviceID),
                                shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let launchLock = try DeviceLaunchLock.acquire(for: paths)
        defer { launchLock.release() }
        guard let record = try RuntimeRecord.readChecked(from: paths.runtimeFile),
              record.pid == pid, record.launchID == launchID else {
            throw MirageError.invalid("Runtime owner changed; refusing to stop another process")
        }

        userStopped = true
        shutdownOwnsCleanup = true
        state = .stopping
        bootTask?.cancel()
        do {
            if let qmp {
                _ = try? await qmp.execute("quit", timeout: shutdownWaits.qmpQuit)
                if !(await waitForExit(pid, timeout: shutdownWaits.gracefulExit)) {
                    lifecycleOperations.terminate(pid)
                    if !(await waitForExit(pid, timeout: shutdownWaits.afterTerminate)) {
                        lifecycleOperations.forceKill(pid)
                        if !(await waitForExit(pid, timeout: shutdownWaits.afterForceKill)) {
                            throw MirageError.process("QEMU pid \(pid) is still alive after bounded shutdown")
                        }
                    }
                }
            } else {
                lifecycleOperations.terminate(pid)
                if !(await waitForExit(pid, timeout: shutdownWaits.afterTerminate)) {
                    lifecycleOperations.forceKill(pid)
                    if !(await waitForExit(pid, timeout: shutdownWaits.afterForceKill)) {
                        throw MirageError.process("QEMU pid \(pid) is still alive after bounded shutdown")
                    }
                }
            }
            if let process {
                process.waitUntilExit()
                exitStatus = process.terminationStatus
            }
            try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID,
                                                  pid: pid, launchID: launchID,
                                                  whileHolding: launchLock)
            shutdownOwnsCleanup = false
            resetRuntimeState()
        } catch {
            shutdownOwnsCleanup = false
            state = .stopping
            userStopped = true
            lastError = error.localizedDescription
            throw error
        }
    }

    public func forceQuit() async throws {
        guard state.isActive else { return }
        guard let pid, let launchID else {
            throw MirageError.process("Active session has no verified QEMU owner")
        }
        let paths = DevicePaths(root: library.deviceDirectory(deviceID),
                                shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let launchLock = try DeviceLaunchLock.acquire(for: paths)
        defer { launchLock.release() }
        guard let record = try RuntimeRecord.readChecked(from: paths.runtimeFile),
              record.pid == pid, record.launchID == launchID else {
            throw MirageError.invalid("Runtime owner changed; refusing to force quit another process")
        }

        userStopped = true
        shutdownOwnsCleanup = true
        state = .stopping
        do {
            lifecycleOperations.forceKill(pid)
            guard await waitForExit(pid, timeout: shutdownWaits.afterForceKill) else {
                throw MirageError.process("QEMU pid \(pid) is still alive after force kill")
            }
            if let process {
                process.waitUntilExit()
                exitStatus = process.terminationStatus
            }
            try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID,
                                                  pid: pid, launchID: launchID,
                                                  whileHolding: launchLock)
            shutdownOwnsCleanup = false
            resetRuntimeState()
        } catch {
            shutdownOwnsCleanup = false
            state = .stopping
            userStopped = true
            lastError = error.localizedDescription
            throw error
        }
    }

    public func restart() async throws {
        try await shutdown()
        while state != .stopped { try await Task.sleep(nanoseconds: 100_000_000) }
        try await start()
    }

    private func waitForExit(_ pid: Int32, timeout: TimeInterval) async -> Bool {
        let interval = timeout.isFinite ? max(0, timeout) : 0
        let deadline = Date().addingTimeInterval(interval)
        while lifecycleOperations.isAlive(pid) {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            await lifecycleOperations.sleep(min(0.1, remaining))
        }
        return true
    }

    private func stopFailedLaunch(pid: Int32, launchID: UUID, paths: DevicePaths,
                                  endpoints: DeviceEndpoints?,
                                  whileHolding launchLock: DeviceLaunchLock) async throws {
        try launchLock.assertHeld(library: library, deviceID: deviceID)
        if lifecycleOperations.isAlive(pid) {
            lifecycleOperations.terminate(pid)
            if !(await waitForExit(pid, timeout: shutdownWaits.afterTerminate)) {
                lifecycleOperations.forceKill(pid)
                guard await waitForExit(pid, timeout: shutdownWaits.afterForceKill) else {
                    throw MirageError.process("Failed QEMU launch is still alive; preserving its runtime owner")
                }
            }
        }
        guard !lifecycleOperations.isAlive(pid) else {
            throw MirageError.process("Failed QEMU launch is still alive; preserving its runtime owner")
        }
        try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID, pid: pid,
                                              launchID: launchID, expectedEndpoints: endpoints,
                                              whileHolding: launchLock)
        try launchLock.assertHeld(for: paths)
    }

    private func removeDeadRuntimeOwner(paths: DevicePaths,
                                       whileHolding launchLock: DeviceLaunchLock) throws {
        try launchLock.assertHeld(for: paths)
        guard let record = try RuntimeRecord.readChecked(from: paths.runtimeFile) else { return }
        guard !HostProcess.isAlive(record.pid) else {
            throw MirageError.invalid("Device has a live runtime owner (pid \(record.pid))")
        }
        try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID,
                                              pid: record.pid, launchID: record.launchID,
                                              whileHolding: launchLock)
    }

    private func cleanupExitedOwner(pid exitedPID: Int32, launchID exitedLaunchID: UUID) async {
        guard pid == exitedPID, launchID == exitedLaunchID,
              !lifecycleOperations.isAlive(exitedPID) else { return }
        let paths = DevicePaths(root: library.deviceDirectory(deviceID),
                                shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        do {
            let launchLock = try DeviceLaunchLock.acquire(for: paths)
            defer { launchLock.release() }
            try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID,
                                                   pid: exitedPID, launchID: exitedLaunchID,
                                                   expectedEndpoints: endpoints, whileHolding: launchLock)
        } catch {
            guard pid == exitedPID, launchID == exitedLaunchID else { return }
            state = .stopping
            lastError = "QEMU exited; runtime cleanup was not completed: \(error.localizedDescription)"
            return
        }
        guard pid == exitedPID, launchID == exitedLaunchID else { return }
        resetRuntimeState()
    }

    public func pause() async {
        guard state == .running, let qmp else { return }
        if (try? await qmp.execute("stop")) != nil { state = .paused }
    }

    public func resume() async {
        guard state == .paused, let qmp else { return }
        if (try? await qmp.execute("cont")) != nil { state = .running }
    }

    // MARK: Attach

    /// Which QEMU sockets `attachIfRunning` opens.
    public struct AttachChannels: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let qmp = AttachChannels(rawValue: 1 << 0)
        public static let console = AttachChannels(rawValue: 1 << 1)
        public static let vnc = AttachChannels(rawValue: 1 << 2)
        public static let all: AttachChannels = [.qmp, .console, .vnc]
    }

    /// Attaches to an emulator started elsewhere. Returns false when none
    /// runs for this device.
    @discardableResult
    public func attachIfRunning(channels: AttachChannels = .all, preferAuxQMP: Bool = false) async -> Bool {
        guard state == .stopped, let device else { return false }
        let paths = library.paths(for: device)
        do {
            let launchLock = try DeviceLaunchLock.acquire(for: paths)
            defer { launchLock.release() }
            guard let record = try RuntimeRecord.readChecked(from: paths.runtimeFile) else { return false }
            guard HostProcess.isAlive(record.pid) else {
                try RuntimeOwnerCleanup.removeIfOwned(library: library, deviceID: deviceID,
                                                      pid: record.pid, launchID: record.launchID,
                                                      whileHolding: launchLock)
                return false
            }
            guard let executable = processPath(record.pid),
                  URL(fileURLWithPath: executable).resolvingSymlinksInPath().path ==
                    URL(fileURLWithPath: record.qemu).resolvingSymlinksInPath().path else {
                lastError = "Runtime owner executable does not match its record"
                return false
            }
            let attachedEndpoints = record.endpoints(paths)
            var connectedQMP: QMPClient?
            if channels.contains(.qmp) {
                // QEMU refuses or displaces an occupied monitor socket, so try each
                // once per round; tools prefer qmpAux while Mirage holds qmp.
                let qmpOrder = preferAuxQMP ? [attachedEndpoints.qmpAux, attachedEndpoints.qmp]
                                            : [attachedEndpoints.qmp, attachedEndpoints.qmpAux]
                let deadline = Date().addingTimeInterval(1)
                while true {
                    for endpoint in qmpOrder where connectedQMP == nil {
                        connectedQMP = try? await QMPClient.connect(endpoint, timeout: 0)
                    }
                    if connectedQMP != nil || Date() > deadline { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            guard HostProcess.isAlive(record.pid),
                  let current = try RuntimeRecord.readChecked(from: paths.runtimeFile),
                  current.pid == record.pid, current.launchID == record.launchID else {
                connectedQMP?.close()
                return false
            }
            lastError = nil
            exitStatus = nil
            userStopped = false
            pid = record.pid
            launchID = record.launchID
            startedAt = record.startedAt
            bluetoothPort = record.bluetoothPort
            commandLine = record.commandLine
            connectionDevice = device
            shell = record.shell ? .unavailable : .disabled
            if let shellPID = record.shellPID { shell = .ready(pid: shellPID) }
            state = .running
            endpoints = attachedEndpoints
            watchExit(pid: record.pid, launchID: record.launchID)
            if let connectedQMP {
                adoptQMP(connectedQMP)
                if let status = try? await connectedQMP.status(), !status.running {
                    state = status.status == "paused" ? .paused : .running
                }
            }
            if channels.contains(.console) {
                // A monitor answering means QEMU's other sockets are open too.
                await attachConsole(attachedEndpoints, timeout: connectedQMP != nil ? 0 : 5)
            }
            if channels.contains(.vnc) {
                await attachScreen(attachedEndpoints)
            }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func adoptQMP(_ q: QMPClient) {
        qmp = q
        Task { await refreshBattery() }
        q.onEvent { [weak self] event, _ in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case "STOP": if self.state == .running { self.state = .paused }
                case "RESUME": if self.state == .paused { self.state = .running }
                default: break
                }
            }
        }
    }

    private func injectShell(_ nsh: NSHInjector.Plan, plan: LaunchPlan,
                             ownerPID: Int32, launchID ownerLaunchID: UUID) async {
        do {
            let shellPID = try await NSHInjector.inject(plan: nsh, gdb: plan.endpoints.gdb)
            let launchLock = try DeviceLaunchLock.acquire(for: plan.paths)
            defer { launchLock.release() }
            guard pid == ownerPID, launchID == ownerLaunchID,
                  HostProcess.isAlive(ownerPID),
                  var record = try RuntimeRecord.readChecked(from: plan.paths.runtimeFile),
                  record.pid == ownerPID, record.launchID == ownerLaunchID else { return }
            record.shellPID = shellPID
            try record.write(to: plan.paths.runtimeFile)
            shell = .ready(pid: shellPID)
        } catch {
            guard pid == ownerPID, launchID == ownerLaunchID else { return }
            shell = .failed(error.localizedDescription)
            _ = try? await qmp?.execute("cont")
        }
        if state == .injectingShell { state = .running }
    }

    private func installConsole(_ c: ConsoleConnection) {
        console = c
        consoleConnected = true
        c.start(onData: { [weak self] data in
            Task { @MainActor in self?.consoleReceived(data) }
        }, onClose: { [weak self] in
            Task { @MainActor in self?.consoleConnected = false }
        })
    }

    private func attachConsole(_ endpoints: DeviceEndpoints, timeout: TimeInterval = 5) async {
        guard let c = try? await ConsoleConnection.connect(endpoints.console, timeout: timeout) else { return }
        installConsole(c)
    }

    private func consoleReceived(_ data: Data) {
        consoleHistory.append(data)
        for h in consoleObservers.values { h(data) }
    }

    private func makeFrameHandler() -> @Sendable (VNCClient.Frame) -> Void {
        let mailbox = frameMailbox
        return { [weak self] frame in
            if mailbox.put(frame) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let f = mailbox.take() else { return }
                        self.deliver(f)
                    }
                }
            }
        }
    }

    private func installScreen(_ v: VNCClient) {
        vnc = v
        let size = v.size
        if size.width > 0, size.height > 0 {
            screenSize = CGSize(width: size.width, height: size.height)
        }
    }

    private func attachScreen(_ endpoints: DeviceEndpoints) async {
        guard let v = try? await VNCClient.connect(endpoints.vnc, timeout: 10, onFrame: makeFrameHandler()) else { return }
        installScreen(v)
    }

    private func deliver(_ frame: VNCClient.Frame) {
        latestFrame = frame
        let size = CGSize(width: frame.width, height: frame.height)
        if screenSize != size { screenSize = size }
        for h in frameObservers.values { h(frame) }
    }

    // MARK: Input & output

    public func astroboxConnectLink() throws -> AstroBoxConnectLink {
        guard state == .running, let port = bluetoothPort,
              let device = connectionDevice, let commandLine else {
            throw MirageError.process("Boot the device with its Bluetooth bridge enabled first")
        }
        return try AstroBoxConnectLink.running(device: device, port: port, commandLine: commandLine,
            credentials: library.paths(for: device).astrobox.appendingPathComponent("credentials.json"))
    }

    public func astroboxConnectURL() throws -> URL {
        try astroboxConnectLink().url
    }

    public func sendConsole(_ data: Data) {
        console?.send(data)
    }

    /// Runs an NSH command line (no output capture; it shows in the console).
    public func run(_ command: String) {
        console?.send(command + "\r")
    }

    /// Runs an NSH command and returns its output (up to the next prompt).
    public func execute(_ command: String, timeout: TimeInterval = 15) async throws -> String {
        guard case .ready = shell, console != nil else {
            throw MirageError.process("The shell is not running on this device")
        }
        var collected = Data()
        var done = false
        let token = observeConsole(replay: false) { data in
            collected.append(data)
            if let text = String(data: collected, encoding: .utf8) ?? String(data: collected, encoding: .isoLatin1),
               NSHOutput.isComplete(text, command: command) {
                done = true
            }
        }
        defer { removeObserver(token) }
        run(command)
        let deadline = Date().addingTimeInterval(timeout)
        while !done && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let text = String(decoding: collected, as: UTF8.self)
        guard done else { throw MirageError.process("Timed out waiting for the NSH prompt:\n\(NSHOutput.body(text, command: command))") }
        return NSHOutput.body(text, command: command)
    }

    #if os(Windows)
    @ObservationIgnored private var pendingTouch: Task<Void, Never>?
    @ObservationIgnored private var touchDown = false
    #endif

    /// Finger at panel pixel coordinates.
    public func touch(x: Int, y: Int, down: Bool) {
        #if os(Windows)
        // Keep Windows pointer events ordered on the session's QMP connection.
        // A short sampling interval lets the emulated touch IRQ complete even
        // when the host sends a press and release in the same message batch.
        guard let qmp, let size = screenSize else { return }
        let previous = pendingTouch
        let transition = touchDown != down
        touchDown = down
        let normalizedX = Double(x) / max(size.width - 1, 1)
        let normalizedY = Double(y) / max(size.height - 1, 1)
        // WinUI's idle run-loop tick can exceed the 500 ms double-tap window.
        // QMP socket I/O is thread-safe and does not require the UI actor.
        pendingTouch = Task.detached {
            await previous?.value
            guard !Task.isCancelled else { return }
            // WinUI can coalesce the last move into pointerReleased. Zinitix
            // reports UP at its last sampled DOWN coordinate, so deliver the
            // release position as motion before lifting the finger.
            if transition && !down {
                try? await qmp.touch(x: normalizedX, y: normalizedY, down: nil)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            try? await qmp.touch(x: normalizedX, y: normalizedY, down: down)
            if transition { try? await Task.sleep(nanoseconds: 60_000_000) }
        }
        #else
        vnc?.pointer(x: x, y: y, pressed: down)
        #endif
    }

    public func button(_ qcode: String, down: Bool) async {
        try? await qmp?.key(qcode, down: down)
    }

    public func press(_ qcode: String, duration: TimeInterval = 0.12) async {
        await button(qcode, down: true)
        try? await Task.sleep(nanoseconds: UInt64(duration * 1e9))
        await button(qcode, down: false)
    }

    /// Reads the battery back from QEMU.
    @discardableResult
    public func refreshBattery() async -> BatteryState? {
        guard let qmp else { return nil }
        if let b = try? await qmp.battery() { battery = b }
        return battery
    }

    /// Sets the emulated battery now and keeps it for the next boot.
    public func setBattery(_ state: BatteryState) async throws {
        let state = BatteryState(level: max(0, min(100, state.level)), charging: state.charging)
        if let qmp, self.state.isActive {
            try await qmp.setBattery(state)
            battery = state
        }
        if var d = device, d.options.battery != state {
            let launchLock = try DeviceLaunchLock.acquire(for: library.paths(for: d))
            defer { launchLock.release() }
            guard let current = library.device(deviceID) else { throw MirageError.notFound("Device not found") }
            d = current
            d.options.battery = state
            try library.saveDevice(d, whileHolding: launchLock)
        }
    }

    public func hmp(_ command: String) async throws -> String {
        guard let qmp else { throw MirageError.process("Not connected to QEMU") }
        return try await qmp.hmp(command)
    }

    /// The current screen as PNG.
    public func screenshotPNG() -> Data? {
        guard let frame = latestFrame ?? vnc?.snapshot(), frame.width > 0 else { return nil }
        #if canImport(CoreGraphics)
        guard let image = Self.cgImage(frame) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
        #else
        return PNGWriter.png(frame)
        #endif
    }

    #if canImport(CoreGraphics)
    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    public nonisolated static func cgImage(_ frame: VNCClient.Frame) -> CGImage? {
        guard frame.width > 0, frame.height > 0,
              let provider = CGDataProvider(data: frame.pixels as CFData) else { return nil }
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.width * 4, space: rgbColorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
    #endif
}

/// Holds the newest frame until the main thread takes it (frames that
/// arrive in between replace it).
final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: VNCClient.Frame?

    /// True when the caller must schedule a take.
    func put(_ f: VNCClient.Frame) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasEmpty = frame == nil
        frame = f
        return wasEmpty
    }

    func take() -> VNCClient.Frame? {
        lock.lock()
        defer { lock.unlock() }
        let f = frame
        frame = nil
        return f
    }
}

struct RuntimeEndpointConnections: Sendable {
    let qmp: QMPClient?
    let vnc: VNCClient?
    let console: ConsoleConnection?
}

/// The single best-effort connection path used when attaching to a runtime
/// record. All clients consume the same persisted endpoint selection.
enum RuntimeEndpointConnector {
    static func connect(_ endpoints: DeviceEndpoints,
                        qmpTimeout: TimeInterval = 1,
                        consoleTimeout: TimeInterval = 5,
                        vncTimeout: TimeInterval = 10) async -> RuntimeEndpointConnections {
        let qmp = await connectQMP(endpoints, timeout: qmpTimeout)
        let console = await connectConsole(endpoints.console, timeout: consoleTimeout)
        let vnc = await connectVNC(endpoints.vnc, timeout: vncTimeout)
        return RuntimeEndpointConnections(qmp: qmp, vnc: vnc, console: console)
    }

    static func connectQMP(_ endpoints: DeviceEndpoints, timeout: TimeInterval = 1) async -> QMPClient? {
        var qmp = try? await QMPClient.connect(endpoints.qmp, timeout: timeout)
        if qmp == nil {
            qmp = try? await QMPClient.connect(endpoints.qmpAux, timeout: timeout)
        }
        return qmp
    }

    static func connectConsole(_ endpoint: QEMUEndpoint, timeout: TimeInterval = 5) async -> ConsoleConnection? {
        try? await ConsoleConnection.connect(endpoint, timeout: timeout)
    }

    static func connectVNC(_ endpoint: QEMUEndpoint, timeout: TimeInterval = 10) async -> VNCClient? {
        try? await VNCClient.connect(endpoint, timeout: timeout)
    }
}

enum RuntimeOwnerGate {
    static func requireInactive(library: MirageLibrary, device: VirtualDevice,
                                whileHolding launchLock: DeviceLaunchLock,
                                processSnapshots: () throws -> [HostProcess.ProcessSnapshot] = {
                                    try HostProcess.processSnapshots()
                                }) throws {
        try launchLock.assertHeld(library: library, deviceID: device.id)
        let paths = library.paths(for: device)
        if let record = try RuntimeRecord.readChecked(from: paths.runtimeFile) {
            guard record.pid > 0 else {
                throw MirageError.invalid("Runtime owner record is malformed; refusing offline access")
            }
            guard !HostProcess.isAlive(record.pid) else {
                throw MirageError.invalid("Device has a live runtime owner (pid \(record.pid))")
            }
        }

        let managedPaths = ManagedRuntimePaths(paths)
        for snapshot in try processSnapshots() {
            let executableIsQEMU = snapshot.executablePath.map(ManagedRuntimePaths.isQEMUIdentifier) == true
            let argvIsQEMU = snapshot.arguments.contains(where: ManagedRuntimePaths.isQEMUIdentifier)
            guard executableIsQEMU || argvIsQEMU else { continue }
            guard snapshot.pid > 0,
                  let executable = snapshot.executablePath,
                  isAbsoluteHostPath(executable),
                  !snapshot.arguments.isEmpty else {
                throw MirageError.invalid("QEMU process snapshot is incomplete; refusing offline access")
            }
            if let path = try ManagedRuntimePaths.referencedPath(in: snapshot.arguments,
                                                                 matching: managedPaths,
                                                                 relativeTo: snapshot.workingDirectory) {
                throw MirageError.invalid("Live QEMU process references a managed device path (pid \(snapshot.pid): \(path))")
            }
        }
    }
}

private struct ManagedRuntimePaths {
    private let exact: Set<String>
    private let logsDirectory: String

    init(_ paths: DevicePaths) {
        let urls = [
            paths.nor, paths.sensorNOR, paths.nand, paths.emmc, paths.pidFile,
            paths.runtimeFile, paths.qmpSocket,
            paths.runtime.appendingPathComponent("qmp-aux.sock"), paths.vncSocket,
            paths.consoleSocket, paths.gdbSocket,
            paths.consoleLog, paths.qemuLog, paths.stdoutLog,
        ]
        exact = Set(urls.compactMap { Self.canonicalPath($0.path) })
        logsDirectory = Self.canonicalPath(paths.logs.path) ?? paths.logs.standardizedFileURL.path
    }

    func contains(_ rawPath: String, relativeTo workingDirectory: String?) throws -> Bool {
        let path = try Self.resolvePath(rawPath, relativeTo: workingDirectory)
        if exact.contains(path) { return true }
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().path == logsDirectory else { return false }
        let name = url.lastPathComponent
        guard name.hasPrefix("uart"), name.hasSuffix(".log") else { return false }
        let digits = name.dropFirst(4).dropLast(4)
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    static func isQEMUIdentifier(_ value: String) -> Bool {
        URL(fileURLWithPath: value).lastPathComponent.lowercased().contains("qemu")
    }

    static func referencedPath(in arguments: [String], matching paths: ManagedRuntimePaths,
                               relativeTo workingDirectory: String?) throws -> String? {
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            if ["-drive", "-blockdev", "-M", "-machine", "-chardev"].contains(option),
               arguments.indices.contains(index + 1) {
                let value = arguments[index + 1]
                if option == "-blockdev", value.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
                    for path in try jsonBlockdevPaths(value) {
                        if try paths.contains(path, relativeTo: workingDirectory) { return path }
                    }
                } else {
                    let keys: Set<String> = option == "-M" || option == "-machine"
                        ? ["flash-image", "sensor-nor", "nand-image"]
                        : option == "-chardev" ? ["path", "logfile"] : ["file", "filename"]
                    for field in qemuFields(value) {
                        guard let separator = field.firstIndex(of: "=") else { continue }
                        let key = String(field[..<separator])
                        let isNestedFilename = option == "-blockdev" && key.hasSuffix(".filename")
                        guard keys.contains(key) || isNestedFilename else { continue }
                        let path = String(field[field.index(after: separator)...])
                        if try paths.contains(path, relativeTo: workingDirectory) { return path }
                    }
                }
                index += 2
                continue
            }

            if ["-qmp", "-gdb", "-vnc"].contains(option), arguments.indices.contains(index + 1) {
                let first = qemuFields(arguments[index + 1]).first ?? ""
                if first.hasPrefix("unix:") {
                    let path = String(first.dropFirst("unix:".count))
                    if try paths.contains(path, relativeTo: workingDirectory) { return path }
                }
                index += 2
                continue
            }

            if option == "-serial", arguments.indices.contains(index + 1) {
                let first = qemuFields(arguments[index + 1]).first ?? ""
                if first.hasPrefix("file:") {
                    let path = String(first.dropFirst("file:".count))
                    if try paths.contains(path, relativeTo: workingDirectory) { return path }
                }
                index += 2
                continue
            }

            if option == "-D", arguments.indices.contains(index + 1) {
                let path = arguments[index + 1]
                if try paths.contains(path, relativeTo: workingDirectory) { return path }
                index += 2
                continue
            }
            index += 1
        }
        return nil
    }

    private static func jsonBlockdevPaths(_ value: String) throws -> [String] {
        guard let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw MirageError.invalid("Cannot parse QEMU JSON blockdev options; refusing offline access")
        }

        var paths = [String]()
        func collect(_ value: Any) {
            if let object = value as? [String: Any] {
                for (key, child) in object {
                    if key == "filename", let path = child as? String {
                        paths.append(path)
                    } else if key == "file", let path = child as? String {
                        paths.append(path)
                    } else {
                        collect(child)
                    }
                }
            } else if let values = value as? [Any] {
                values.forEach(collect)
            }
        }
        collect(object)
        return paths
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard isAbsoluteHostPath(path) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
            .resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func resolvePath(_ path: String, relativeTo workingDirectory: String?) throws -> String {
        guard !path.isEmpty, !path.utf8.contains(0) else {
            throw MirageError.invalid("QEMU process contains an invalid path argument")
        }
        let url: URL
        if isAbsoluteHostPath(path) {
            url = URL(fileURLWithPath: path)
        } else {
            guard let workingDirectory, isAbsoluteHostPath(workingDirectory) else {
                throw MirageError.invalid("Cannot resolve relative QEMU path without a verified working directory")
            }
            url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true))
        }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard isAbsoluteHostPath(canonical) else {
            throw MirageError.invalid("Cannot canonicalize QEMU path argument")
        }
        return canonical
    }

    private static func qemuFields(_ value: String) -> [String] {
        var fields = [String]()
        var field = ""
        let characters = Array(value)
        var index = 0
        while index < characters.count {
            if characters[index] == "," {
                if index + 1 < characters.count, characters[index + 1] == "," {
                    field.append(",")
                    index += 2
                } else {
                    fields.append(field)
                    field = ""
                    index += 1
                }
            } else {
                field.append(characters[index])
                index += 1
            }
        }
        fields.append(field)
        return fields
    }
}

enum RuntimeOwnerCleanup {
    static func removeIfOwned(library: MirageLibrary, deviceID: UUID, pid: Int32,
                              launchID: UUID, expectedEndpoints: DeviceEndpoints? = nil,
                              whileHolding launchLock: DeviceLaunchLock) throws {
        #if canImport(Darwin)
        try launchLock.assertHeld(library: library, deviceID: deviceID)
        guard !HostProcess.isAlive(pid) else {
            throw MirageError.process("QEMU pid \(pid) is still alive; preserving its runtime owner")
        }
        let paths = DevicePaths(root: library.deviceDirectory(deviceID),
                                shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let record = try RuntimeRecord.readChecked(from: paths.runtimeFile)
        let endpoints: DeviceEndpoints
        if let record {
            guard record.pid == pid, record.launchID == launchID else {
                throw MirageError.invalid("Runtime owner changed; refusing to clean another launch")
            }
            endpoints = record.endpoints
        } else if let expectedEndpoints {
            endpoints = expectedEndpoints
        } else {
            throw MirageError.invalid("Runtime owner record is missing; refusing unscoped cleanup")
        }

        try removeUnixSockets(for: endpoints, paths: paths)
        if record != nil { try removeRuntimeRecord(paths.runtimeFile, pid: pid, launchID: launchID) }
        let runtimeDirectory = paths.runtime
        _ = runtimeDirectory.path.withCString { Darwin.rmdir($0) }
        #elseif os(Windows) || canImport(Glibc)
        try launchLock.assertHeld(library: library, deviceID: deviceID)
        guard !HostProcess.isAlive(pid) else {
            throw MirageError.process("QEMU pid \(pid) is still alive; preserving its runtime owner")
        }
        let paths = DevicePaths(root: library.deviceDirectory(deviceID),
                                shortID: String(deviceID.uuidString.prefix(8)).lowercased())
        let record = try RuntimeRecord.readChecked(from: paths.runtimeFile)
        if let record {
            guard record.pid == pid, record.launchID == launchID else {
                throw MirageError.invalid("Runtime owner changed; refusing to clean another launch")
            }
            #if canImport(Glibc)
            let endpoints = [record.endpoints.qmp, record.endpoints.qmpAux, record.endpoints.vnc,
                             record.endpoints.console, record.endpoints.gdb]
            for endpoint in endpoints {
                if case .unix(let path) = endpoint {
                    var info = stat()
                    if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK {
                        _ = unlink(path)
                    }
                }
            }
            #endif
            try? FileManager.default.removeItem(at: paths.runtimeFile)
        } else if expectedEndpoints == nil {
            throw MirageError.invalid("Runtime owner record is missing; refusing unscoped cleanup")
        }
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: paths.runtime.path),
           entries.isEmpty {
            try? FileManager.default.removeItem(at: paths.runtime)
        }
        #else
        throw MirageError.invalid("Runtime cleanup is unavailable on this platform")
        #endif
    }

    private static func removeUnixSockets(for endpoints: DeviceEndpoints, paths: DevicePaths) throws {
        #if canImport(Darwin)
        let values = [endpoints.qmp, endpoints.qmpAux, endpoints.vnc, endpoints.console, endpoints.gdb]
        guard values.allSatisfy({ if case .unix = $0 { true } else { false } }) else { return }
        let expectedNames = ["qmp.sock", "qmp-aux.sock", "vnc.sock", "console.sock", "gdb.sock"]
        let socketPaths = values.compactMap { endpoint -> String? in
            if case .unix(let path) = endpoint { return path }
            return nil
        }
        guard let first = socketPaths.first else { return }
        let directory = URL(fileURLWithPath: first).deletingLastPathComponent()
        guard directory.lastPathComponent == paths.runtime.lastPathComponent,
              socketPaths.count == expectedNames.count,
              zip(socketPaths, expectedNames).allSatisfy({ URL(fileURLWithPath: $0.0).deletingLastPathComponent() == directory && URL(fileURLWithPath: $0.0).lastPathComponent == $0.1 }) else {
            throw MirageError.invalid("Runtime record contains unexpected Unix socket paths")
        }
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return }
            throw MirageError.io("Cannot safely open runtime socket directory")
        }
        defer { Darwin.close(descriptor) }
        var openedDirectory = stat()
        var namedDirectory = stat()
        guard fstat(descriptor, &openedDirectory) == 0,
              lstat(directory.path, &namedDirectory) == 0,
              openedDirectory.st_dev == namedDirectory.st_dev,
              openedDirectory.st_ino == namedDirectory.st_ino,
              (openedDirectory.st_mode & S_IFMT) == S_IFDIR else {
            throw MirageError.io("Runtime socket directory changed during cleanup")
        }

        var socketsToRemove: [String] = []
        for name in expectedNames {
            var info = stat()
            let result = name.withCString { fstatat(descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }
            if result != 0 {
                if errno == ENOENT { continue }
                throw MirageError.io("Cannot inspect runtime socket \(name)")
            }
            guard (info.st_mode & S_IFMT) == S_IFSOCK else {
                throw MirageError.invalid("Refusing to remove non-socket runtime path \(name)")
            }
            socketsToRemove.append(name)
        }
        for name in socketsToRemove {
            let result = name.withCString { unlinkat(descriptor, $0, 0) }
            guard result == 0 || errno == ENOENT else {
                throw MirageError.io("Cannot remove runtime socket \(name)")
            }
        }
        #else
        throw MirageError.invalid("Runtime socket cleanup is unavailable on this platform")
        #endif
    }

    private static func removeRuntimeRecord(_ url: URL, pid: Int32, launchID: UUID) throws {
        #if canImport(Darwin)
        let directory = url.deletingLastPathComponent()
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw MirageError.io("Cannot safely open device runtime directory") }
        defer { Darwin.close(descriptor) }
        let name = url.lastPathComponent
        let file = name.withCString { Darwin.openat(descriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard file >= 0 else { throw MirageError.io("Cannot safely open runtime owner record") }
        defer { Darwin.close(file) }
        var opened = stat()
        var named = stat()
        guard fstat(file, &opened) == 0,
              name.withCString({ fstatat(descriptor, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG else {
            throw MirageError.io("Runtime owner record changed during cleanup")
        }
        let data = try readAll(file, size: opened.st_size)
        let record = try MirageLibrary.decoder.decode(RuntimeRecord.self, from: data)
        guard record.pid == pid, record.launchID == launchID else {
            throw MirageError.invalid("Runtime owner changed during cleanup")
        }
        var current = stat()
        guard name.withCString({ fstatat(descriptor, $0, &current, AT_SYMLINK_NOFOLLOW) }) == 0,
              current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else {
            throw MirageError.io("Runtime owner record pathname changed before removal")
        }
        guard name.withCString({ unlinkat(descriptor, $0, 0) }) == 0 else {
            throw MirageError.io("Cannot remove runtime owner record: \(String(cString: strerror(errno)))")
        }
        #else
        throw MirageError.invalid("Runtime record cleanup is unavailable on this platform")
        #endif
    }

    fileprivate static func readAll(_ descriptor: Int32, size: off_t) throws -> Data {
        #if canImport(Darwin)
        guard size >= 0, size <= 1 << 20 else { throw MirageError.invalid("Runtime owner record is too large") }
        var data = Data(count: Int(size))
        let count = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return size == 0 ? 0 : -1 }
            var completed = 0
            while completed < buffer.count {
                let n = pread(descriptor, base.advanced(by: completed), buffer.count - completed,
                              off_t(completed))
                guard n > 0 else { return -1 }
                completed += n
            }
            return completed
        }
        guard count == Int(size) else { throw MirageError.io("Cannot read runtime owner record") }
        return data
        #else
        throw MirageError.invalid("Runtime record reading is unavailable on this platform")
        #endif
    }
}

/// What a running emulator left behind for others to attach to.
public struct RuntimeRecord: Codable, Sendable {
    public var pid: Int32
    public var qemu: String
    public var startedAt: Date
    public var bluetoothPort: Int?
    public var shell: Bool
    public var shellPID: Int?
    public var commandLine: String
    public var endpoints: DeviceEndpoints
    public var launchID: UUID

    private enum CodingKeys: String, CodingKey {
        case pid, qemu, startedAt, bluetoothPort, shell, shellPID, commandLine, endpoints, launchID
    }

    public init(pid: Int32, qemu: String, startedAt: Date, bluetoothPort: Int?, shell: Bool,
                shellPID: Int? = nil, commandLine: String, endpoints: DeviceEndpoints, launchID: UUID) {
        self.pid = pid
        self.qemu = qemu
        self.startedAt = startedAt
        self.bluetoothPort = bluetoothPort
        self.shell = shell
        self.shellPID = shellPID
        self.commandLine = commandLine
        self.endpoints = endpoints
        self.launchID = launchID
    }

    public init(from decoder: Decoder) throws {
        let all = try decoder.container(keyedBy: StrictRuntimeJSONKey.self)
        let required: Set<String> = ["pid", "qemu", "startedAt", "shell", "commandLine", "endpoints", "launchID"]
        let allowed = required.union(["bluetoothPort", "shellPID"])
        let actual = Set(all.allKeys.map(\.stringValue))
        guard required.isSubset(of: actual), actual.isSubset(of: allowed) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Runtime record keys do not match the strict schema"))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pid = try container.decode(Int32.self, forKey: .pid)
        qemu = try container.decode(String.self, forKey: .qemu)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        bluetoothPort = try container.decodeIfPresent(Int.self, forKey: .bluetoothPort)
        shell = try container.decode(Bool.self, forKey: .shell)
        shellPID = try container.decodeIfPresent(Int.self, forKey: .shellPID)
        commandLine = try container.decode(String.self, forKey: .commandLine)
        endpoints = try container.decode(DeviceEndpoints.self, forKey: .endpoints)
        launchID = try container.decode(UUID.self, forKey: .launchID)

        guard pid > 0, isAbsoluteHostPath(qemu),
              bluetoothPort.map({ (1...65_535).contains($0) }) ?? true,
              shellPID.map({ $0 > 0 }) ?? true,
              shell || shellPID == nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Runtime record contains invalid owner values"))
        }
        try endpoints.validate()
    }

    public func endpoints(_ paths: DevicePaths) -> DeviceEndpoints {
        endpoints
    }

    public func write(to url: URL) throws {
        guard pid > 0, isAbsoluteHostPath(qemu),
              bluetoothPort.map({ (1...65_535).contains($0) }) ?? true,
              shellPID.map({ $0 > 0 }) ?? true,
              shell || shellPID == nil else {
            throw MirageError.invalid("Runtime record contains invalid owner values")
        }
        try endpoints.validate()
        try MirageLibrary.writeAtomically(try MirageLibrary.encoder.encode(self), to: url)
    }

    public static func read(from url: URL) -> RuntimeRecord? {
        try? readChecked(from: url)
    }

    static func readChecked(from url: URL) throws -> RuntimeRecord? {
        #if canImport(Darwin)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw MirageError.io("Cannot safely open runtime owner record: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(descriptor) }
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG else {
            throw MirageError.invalid("Runtime owner record is not a stable regular file")
        }
        let data = try RuntimeOwnerCleanup.readAll(descriptor, size: opened.st_size)
        return try MirageLibrary.decoder.decode(RuntimeRecord.self, from: data)
        #else
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try MirageLibrary.decoder.decode(RuntimeRecord.self, from: data)
        #endif
    }

    /// The record if its process still runs.
    public static func live(at url: URL) -> RuntimeRecord? {
        guard let r = read(from: url), HostProcess.isAlive(r.pid), processPath(r.pid)?.contains("qemu") == true else { return nil }
        return r
    }
}

private struct StrictRuntimeJSONKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

func processPath(_ pid: Int32) -> String? {
    HostProcess.executablePath(pid)
}
