import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Signals and queries for a process by PID (QEMU outlives the Mirage that
/// started it, so it is often not our own `Process`).
public enum HostProcess {
    struct ProcessSnapshot: Sendable {
        let pid: Int32
        let executablePath: String?
        let arguments: [String]
        let workingDirectory: String?

        init(pid: Int32, executablePath: String?, arguments: [String],
             workingDirectory: String? = nil) {
            self.pid = pid
            self.executablePath = executablePath
            self.arguments = arguments
            self.workingDirectory = workingDirectory
        }
    }

    #if os(Windows)
    private static let synchronize: DWORD = 0x0010_0000
    private static let queryLimitedInformation: DWORD = 0x1000
    private static let terminateRight: DWORD = 0x0001

    private static func withHandle<R>(_ pid: Int32, _ access: DWORD, _ body: (HANDLE) -> R) -> R? {
        guard let h = OpenProcess(access, false, DWORD(bitPattern: pid)) else { return nil }
        defer { CloseHandle(h) }
        return body(h)
    }
    #endif

    public static func isAlive(_ pid: Int32) -> Bool {
        #if os(Windows)
        return withHandle(pid, synchronize) { WaitForSingleObject($0, 0) == DWORD(WAIT_TIMEOUT) } ?? false
        #else
        return kill(pid, 0) == 0
        #endif
    }

    /// Asks the process to quit (SIGTERM; on Windows there is no polite
    /// signal for a console-less process, so this ends it).
    public static func terminate(_ pid: Int32) {
        #if os(Windows)
        _ = withHandle(pid, terminateRight) { TerminateProcess($0, 1) }
        #else
        kill(pid, SIGTERM)
        #endif
    }

    public static func forceKill(_ pid: Int32) {
        #if os(Windows)
        _ = withHandle(pid, terminateRight) { TerminateProcess($0, 9) }
        #else
        kill(pid, SIGKILL)
        #endif
    }

    /// Full path of the process's executable.
    public static func executablePath(_ pid: Int32) -> String? {
        #if canImport(Darwin)
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
        #elseif os(Windows)
        return withHandle(pid, queryLimitedInformation) { h -> String? in
            var buf = [WCHAR](repeating: 0, count: 32768)
            var size = DWORD(buf.count)
            guard QueryFullProcessImageNameW(h, 0, &buf, &size) else { return nil }
            return String(decodingCString: buf, as: UTF16.self)
        } ?? nil
        #else
        return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")
        #endif
    }

    /// Captures process identity and argv for QEMU processes and script
    /// interpreters. Process-list sizing is retried once if the host changes
    /// while the snapshot is being collected.
    static func processSnapshots() throws -> [ProcessSnapshot] {
        #if canImport(Darwin)
        let pids = try processIDs()
        var snapshots = [ProcessSnapshot]()
        snapshots.reserveCapacity(pids.count)

        for pid in pids where pid > 0 {
            // Skip exited processes (ESRCH) and processes owned by other users
            // (EPERM, e.g. root qemu-ga guest agent on macOS CI VMs) whose
            // KERN_PROCARGS2 argv cannot be read by an unprivileged user.
            if kill(pid, 0) != 0 { continue }
            let reportedName = processName(pid)
            let executable = executablePath(pid)
            guard let name = reportedName ?? executable.map({ URL(fileURLWithPath: $0).lastPathComponent }) else {
                if !processMayStillExist(pid) { continue }
                snapshots.append(ProcessSnapshot(pid: pid, executablePath: nil, arguments: []))
                continue
            }

            let isQEMU = isQEMUIdentifier(name) || executable.map(isQEMUIdentifier) == true
            let isInterpreter = isScriptInterpreter(name) ||
                executable.map(isScriptInterpreter) == true
            let needsArguments = isQEMU || isInterpreter
            let arguments: [String]
            if needsArguments {
                do {
                    arguments = try processArguments(pid)
                } catch ProcessArgumentsError.permissionDenied {
                    if !isQEMU {
                        arguments = []
                    } else {
                        if !processMayStillExist(pid) { continue }
                        throw MirageError.process("Cannot read complete argv for process \(pid)")
                    }
                } catch {
                    if !processMayStillExist(pid) { continue }
                    throw error
                }
            } else {
                arguments = []
            }

            if isQEMU && executable == nil {
                if !processMayStillExist(pid) { continue }
                throw MirageError.process("Cannot verify executable path for a QEMU process")
            }
            let isQEMUCandidate = isQEMU || arguments.contains(where: isQEMUIdentifier)
            let workingDirectory = isQEMUCandidate ? processCurrentDirectory(pid) : nil
            if isQEMUCandidate && workingDirectory == nil && !processMayStillExist(pid) {
                continue
            }
            snapshots.append(ProcessSnapshot(pid: pid, executablePath: executable,
                                             arguments: arguments,
                                             workingDirectory: workingDirectory))
        }
        return snapshots
        #elseif os(Windows) || canImport(Glibc)
        return []
        #else
        throw MirageError.invalid("Process snapshots are unavailable on this platform")
        #endif
    }

    #if canImport(Darwin)
    private static func processIDs() throws -> [Int32] {
        for attempt in 0...1 {
            let reported = proc_listallpids(nil, 0)
            guard reported > 0, reported < 1_000_000 else {
                throw MirageError.process("Cannot size the host process snapshot")
            }
            let capacity = Int(reported) + 16
            var pids = [Int32](repeating: 0, count: capacity)
            let copied = pids.withUnsafeMutableBufferPointer { buffer in
                proc_listallpids(buffer.baseAddress,
                                 Int32(buffer.count * MemoryLayout<Int32>.stride))
            }
            guard copied >= 0 else {
                throw MirageError.process("Cannot enumerate host processes")
            }
            if Int(copied) < capacity {
                return Array(pids.prefix(Int(copied)).filter { $0 > 0 })
            }
            if attempt == 1 {
                throw MirageError.process("Host process list changed during both snapshot attempts")
            }
        }
        throw MirageError.process("Cannot complete the host process snapshot")
    }

    private static func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let count = proc_name(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return String(cString: buffer)
    }

    private enum ProcessArgumentsError: Error {
        case permissionDenied
    }

    private static func processArguments(_ pid: Int32) throws -> [String] {
        // KERN_PROCARGS2 is 49 in Darwin's sysctl.h. It is conditionally
        // exposed by Apple's headers, so keep the SDK value local here.
        var mib: [Int32] = [CTL_KERN, 49, pid]
        var requiredSize = 0
        let sizingResult = mib.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), nil, &requiredSize, nil, 0)
        }
        guard sizingResult == 0, requiredSize >= MemoryLayout<Int32>.size else {
            let err = errno
            if err == EPERM || err == EACCES || err == EINVAL {
                throw ProcessArgumentsError.permissionDenied
            }
            throw MirageError.process("Cannot size argv for process \(pid)")
        }

        var bytes = [UInt8](repeating: 0, count: requiredSize)
        var actualSize = requiredSize
        let readResult = bytes.withUnsafeMutableBytes { storage in
            mib.withUnsafeMutableBufferPointer {
                sysctl($0.baseAddress, u_int($0.count), storage.baseAddress,
                       &actualSize, nil, 0)
            }
        }
        guard readResult == 0, actualSize <= bytes.count,
              actualSize >= MemoryLayout<Int32>.size else {
            let err = errno
            if readResult != 0 && (err == EPERM || err == EACCES || err == EINVAL) {
                throw ProcessArgumentsError.permissionDenied
            }
            throw MirageError.process("Cannot read complete argv for process \(pid)")
        }
        bytes.removeSubrange(actualSize..<bytes.count)

        let argumentCount = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argumentCount > 0, argumentCount <= 65_536 else {
            throw MirageError.process("Process \(pid) has invalid argv metadata")
        }

        var cursor = MemoryLayout<Int32>.size
        guard let executableEnd = bytes[cursor...].firstIndex(of: 0) else {
            throw MirageError.process("Process \(pid) has incomplete argv metadata")
        }
        cursor = executableEnd + 1
        while cursor < bytes.count, bytes[cursor] == 0 { cursor += 1 }

        var arguments = [String]()
        arguments.reserveCapacity(Int(argumentCount))
        for _ in 0..<argumentCount {
            guard cursor < bytes.count else {
                throw MirageError.process("Process \(pid) has truncated argv")
            }
            let start = cursor
            while cursor < bytes.count, bytes[cursor] != 0 { cursor += 1 }
            guard cursor < bytes.count,
                  let argument = String(bytes: bytes[start..<cursor], encoding: .utf8) else {
                throw MirageError.process("Process \(pid) has invalid or truncated argv")
            }
            arguments.append(argument)
            cursor += 1
        }
        return arguments
    }

    private static func processCurrentDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let expectedSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let copied = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, expectedSize)
        guard copied == expectedSize else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return path
    }

    private static func processMayStillExist(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func isQEMUIdentifier(_ value: String) -> Bool {
        URL(fileURLWithPath: value).lastPathComponent.lowercased().contains("qemu")
    }

    private static func isScriptInterpreter(_ value: String) -> Bool {
        let name = URL(fileURLWithPath: value).lastPathComponent.lowercased()
        return ["sh", "bash", "zsh", "dash", "ksh", "python", "python2", "python3",
                "perl", "ruby", "env"].contains(name)
    }
    #endif

    /// Calls `handler` on the main queue once the process exits.
    public static func watchExit(_ pid: Int32, handler: @escaping @MainActor () -> Void) -> ExitWatch {
        #if canImport(Darwin)
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler {
            MainActor.assumeIsolated { handler() }
        }
        src.resume()
        return ExitWatch(cancel: { src.cancel() })
        #else
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler {
            guard !isAlive(pid) else { return }
            timer.cancel()
            MainActor.assumeIsolated { handler() }
        }
        timer.resume()
        return ExitWatch(cancel: { timer.cancel() })
        #endif
    }

    public final class ExitWatch {
        private let onCancel: () -> Void
        init(cancel: @escaping () -> Void) { onCancel = cancel }
        public func cancel() { onCancel() }
    }
}
