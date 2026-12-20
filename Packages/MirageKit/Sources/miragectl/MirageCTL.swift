#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import MirageKit

let usage = """
usage: miragectl <command> [arguments]

Library
  library [PATH]                     show (or set) the library location
  qemu                               show the QEMU binary and its boards
  profiles                           list device profiles

Firmware
  firmware list                      firmware in the library
  firmware import PATH               import a full OTA package (.zip/.bin or directory)
  firmware archive [--all] [QUERY]   releases on MiWearFirmwareArchives (emulatable ones)
  firmware download TAG|PRODUCT      download a full package and import it
  firmware rm ID                     remove firmware from the library

Devices
  list                               devices and their state
  create NAME --firmware ID [--profile ID] [--authkey HEX] [--unbound] [--no-shell]
  info DEVICE                        device details and factory data
  erase DEVICE                       rebuild storage (keeps identity and keys)
  delete DEVICE
  boot DEVICE [--no-shell]           boot in the background
  boot-q64gl-local DEVICE            boot an isolated local Q64GL library (see Q64GL.md)
  shutdown DEVICE
  screenshot DEVICE FILE.png
  view DEVICE [--blocks]             show and touch the screen in the terminal (Ctrl-q quits);
                                     click hardware buttons or press 1..9 / c / s (C/S holds), Esc backs, u hides UI;
                                     kitty graphics, else (or with --blocks) half blocks
  tap DEVICE X Y                     touch the panel (pixels)
  swipe DEVICE X0 Y0 X1 Y1 [MS]
  button DEVICE QCODE [--hold SEC]   press a hardware key (home, pgdn, ...)
  battery DEVICE [LEVEL] [--charging|--discharging]
                                     show or set the battery (percent, charger plugged)
  sh DEVICE COMMAND...               run an NSH command, print its output
  console DEVICE                     interactive console (Ctrl-] quits)

Files (VOLUME: "live" on a running device, else a partition from `fs volumes`)
  fs volumes DEVICE                  file systems of the device
  fs ls DEVICE VOLUME [PATH]
  fs get DEVICE VOLUME PATH [OUT]    copy a file off the device (stdout without OUT)
  fs put DEVICE VOLUME FILE PATH     copy a file onto the device
  fs mkdir|rm DEVICE VOLUME PATH
  fs mv DEVICE VOLUME PATH NEWPATH
  fs replace DEVICE VOLUME IMAGE     write a romfs image over a romfs partition

Images
  image nor OUT --size BYTES --part main|sensor [--did N --psn S --mac ADDR --prop K=V ...]
  image nand OUT --resource FILE
  image emmc OUT FIRMWARE_DIR
  image gpt FILE                     print an eMMC image's partitions
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("miragectl: \(msg)\n".utf8))
    exit(1)
}

struct Args {
    var positional: [String] = []
    var options: [String: [String]] = [:]
    var flags: Set<String> = []

    init(_ argv: ArraySlice<String>, valued: Set<String>) {
        var it = argv.makeIterator()
        while let a = it.next() {
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if valued.contains(key) {
                    guard let v = it.next() else { fail("--\(key) needs a value") }
                    options[key, default: []].append(v)
                } else {
                    flags.insert(key)
                }
            } else {
                positional.append(a)
            }
        }
    }

    func value(_ k: String) -> String? { options[k]?.last }
}

func bytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

final class ProgressLine: @unchecked Sendable {
    private var last = ""
    private let lock = NSLock()

    func update(_ fraction: Double, _ label: String) {
        let line = String(format: "%3.0f%% %@", fraction * 100, label)
        lock.lock()
        defer { lock.unlock() }
        guard line != last else { return }
        last = line
        FileHandle.standardError.write(Data("\r\u{1B}[K\(line)".utf8))
    }

    func done() {
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
    }
}

@MainActor
func session(for device: VirtualDevice, _ library: MirageLibrary,
             channels: DeviceSession.AttachChannels = .all) async -> DeviceSession {
    let s = DeviceSession(deviceID: device.id, library: library)
    await s.attachIfRunning(channels: channels, preferAuxQMP: true)
    return s
}

@MainActor
func waitForScreen(_ s: DeviceSession) async {
    for _ in 0..<50 where s.latestFrame == nil {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
}

@MainActor
func run() async throws {
    let argv = CommandLine.arguments.dropFirst()
    guard let cmd = argv.first else { print(usage); return }
    let library = try MirageLibrary.shared()
    let rest = argv.dropFirst()
    let args = Args(rest, valued: ["firmware", "profile", "authkey", "hold", "size", "part", "did", "psn", "mac",
                                   "prop", "resource", "system", "timeout"])

    func device(_ i: Int = 0) -> VirtualDevice {
        guard args.positional.count > i else { fail("missing DEVICE") }
        guard let d = library.findDevice(args.positional[i]) else { fail("no device \(args.positional[i])") }
        return d
    }

    switch cmd {
    case "help", "-h", "--help":
        print(usage)

    case "library":
        if let path = args.positional.first {
            MirageLibrary.setConfiguredRoot(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            print("library: \(MirageLibrary.configuredRoot.path)")
        } else {
            print(library.root.path)
        }

    case "qemu":
        for c in QEMULocator.candidates() {
            print("\(c.exists ? "*" : " ") \(c.title): \(c.url.path)")
        }
        guard let q = QEMULocator.locate() else { fail("no qemu-system-arm found (make qemu)") }
        print(QEMULocator.version(of: q) ?? "")
        print("boards: \(QEMULocator.boards(of: q).joined(separator: ", "))")

    case "profiles":
        for p in library.profiles() {
            print("\(p.id.padding(toLength: 10, withPad: " ", startingAt: 0)) \(p.name) [\(p.chip), board \(p.qemuBoard), \(p.screen.width)x\(p.screen.height), \(p.storage.kindTitle)]\(p.builtin ? "" : " (custom)")")
        }

    case "firmware":
        let sub = args.positional.first ?? "list"
        let pos = Array(args.positional.dropFirst())
        switch sub {
        case "list":
            for f in library.firmwares() {
                let runs = library.profiles(for: f).map(\.id).joined(separator: ",")
                print("\(f.id)\n    \(f.marketingName) \(f.version) \(f.chip ?? "?") \(bytes(f.totalSize)) profiles: \(runs.isEmpty ? "none" : runs)")
            }
        case "import":
            guard let path = pos.first else { fail("missing PATH") }
            let p = ProgressLine()
            let fw = try await FirmwareImporter(library: library).importPackage(
                at: URL(fileURLWithPath: (path as NSString).expandingTildeInPath),
                replace: args.flags.contains("replace"), progress: { p.update($0, $1) })
            p.done()
            print("imported \(fw.id) (\(fw.marketingName) \(fw.version), \(fw.chip ?? "?"))")
        case "archive":
            let client = FirmwareArchiveClient(library: library)
            let releases = try await client.fetch()
            let profiles = library.profiles()
            let q = pos.first?.lowercased()
            for r in releases {
                let runs = profiles.contains { $0.runs(product: r.product) }
                guard args.flags.contains("all") || runs else { continue }
                if let q, !(r.product.lowercased().contains(q) || r.marketingName.lowercased().contains(q)) { continue }
                let full = r.fullPackage.map { bytes($0.size) } ?? "no full package"
                print("\(runs ? "*" : " ") \(r.tag)  \(r.marketingName) \(r.version)  \(full)")
            }
        case "download":
            guard let q = pos.first else { fail("missing TAG or PRODUCT") }
            let client = FirmwareArchiveClient(library: library)
            var releases = client.cached()?.releases ?? []
            if releases.isEmpty { releases = try await client.fetch() }
            guard let r = releases.first(where: { $0.tag == q }) ?? releases.first(where: { $0.product == q || $0.product.hasSuffix("." + q) }),
                  let asset = r.fullPackage else { fail("no release with a full package matches \(q)") }
            let p = ProgressLine()
            let file = try await ArchiveDownload(asset: asset, into: library.downloadsDirectory).start { done, total in
                p.update(Double(done) / Double(max(total, 1)), "Downloading \(asset.name) (\(bytes(done)) / \(bytes(total)))")
            }
            p.done()
            let fw = try await FirmwareImporter(library: library).importPackage(
                at: file, origin: .archive(tag: r.tag, asset: asset.name, notes: r.notes), progress: { p.update($0, $1) })
            p.done()
            try? FileManager.default.removeItem(at: file)
            print("imported \(fw.id)")
        case "rm":
            guard let id = pos.first else { fail("missing ID") }
            try library.deleteFirmware(id)
        default:
            fail("unknown firmware command \(sub)")
        }

    case "list":
        for d in library.devices() {
            let live = RuntimeRecord.live(at: library.paths(for: d).runtimeFile)
            let state = live.map { "Booted (pid \($0.pid)\($0.bluetoothPort.map { ", BT :\($0)" } ?? ""))" } ?? "Shut Down"
            print("\(d.shortID)  \(d.name.padding(toLength: 30, withPad: " ", startingAt: 0)) \(d.profileID.padding(toLength: 6, withPad: " ", startingAt: 0)) \(library.firmware(d.firmwareID)?.version ?? "?")  \(state)")
        }

    case "create":
        guard let name = args.positional.first else { fail("missing NAME") }
        guard let fwID = args.value("firmware"), let fw = library.firmware(fwID) ?? library.firmwares().first(where: { $0.id.hasPrefix(fwID) }) else {
            fail("--firmware ID required (miragectl firmware list)")
        }
        let profile = args.value("profile").flatMap(library.profile)
        var binding = BindInfo.generate()
        if let key = args.value("authkey") { binding.authKey = key.lowercased() }
        if args.flags.contains("unbound") { binding.bound = false }
        var opts = RuntimeOptions()
        opts.shell = !args.flags.contains("no-shell")
        var d = try library.makeDevice(name: name, firmware: fw, profile: profile, binding: binding, options: opts)
        let creationLock = try DeviceLaunchLock.acquire(for: library.paths(for: d))
        defer { creationLock.release() }
        try library.saveDevice(d, whileHolding: creationLock)
        creationLock.release()
        let p = ProgressLine()
        do {
            try await DeviceStorage(library: library).provision(&d) { p.update($0, $1) }
        } catch {
            if let cleanupLock = try? DeviceLaunchLock.acquire(for: library.paths(for: d)) {
                defer { cleanupLock.release() }
                try? library.deleteDevice(d.id, whileHolding: cleanupLock)
            }
            throw error
        }
        p.done()
        print("created \(d.name) (\(d.id.uuidString)) AuthKey \(d.binding.authKey)")

    case "info":
        let d = device()
        let storage = DeviceStorage(library: library)
        print("name:      \(d.name)\nid:        \(d.id.uuidString)\nprofile:   \(d.profileID)\nfirmware:  \(d.firmwareID)")
        print("did:       \(d.identity.did)\nserial:    \(d.identity.serial)\nbt addr:   \(d.identity.bluetoothAddress)")
        print("bound:     \(d.binding.bound)  authkey \(d.binding.authKey)")
        do {
            let snapshot = try await storage.inspectOffline(deviceID: d.id)
            for image in snapshot.images {
                print("\(image.role.title.padding(toLength: 11, withPad: " ", startingAt: 0)) \(image.exists ? "\(bytes(image.size)) (\(bytes(image.allocated)) on disk)" : "missing")")
            }
            if let error = snapshot.factoryError {
                print("factory.prop: unavailable (\(error))")
            } else {
                print("factory.prop:")
                for property in snapshot.factoryProperties { print("  \(property.key)=\(property.value)") }
            }
        } catch {
            print("storage: unavailable (\(error.localizedDescription))")
        }
        if let r = RuntimeRecord.live(at: library.paths(for: d).runtimeFile) {
            print("running:   pid \(r.pid), started \(r.startedAt)\(r.bluetoothPort.map { ", Bluetooth bridge 127.0.0.1:\($0)" } ?? "")")
        }

    case "erase":
        var d = device()
        let p = ProgressLine()
        try await DeviceStorage(library: library).erase(&d) { p.update($0, $1) }
        p.done()
        print("erased \(d.name)")

    case "delete":
        let d = device()
        let launchLock = try DeviceLaunchLock.acquire(for: library.paths(for: d))
        defer { launchLock.release() }
        if FileManager.default.fileExists(atPath: library.paths(for: d).runtimeFile.path) {
            guard let record = RuntimeRecord.read(from: library.paths(for: d).runtimeFile) else {
                fail("\(d.name) has a malformed runtime record; refusing to delete")
            }
            if HostProcess.isAlive(record.pid) { fail("\(d.name) is running") }
        }
        try library.deleteDevice(d.id, whileHolding: launchLock)
        print("deleted \(d.name)")

    case "boot", "boot-q64gl-local":
        var d = device()
        let s = DeviceSession(deviceID: d.id, library: library)
        if await s.attachIfRunning(channels: []) { fail("\(d.name) is already running") }
        let shellOverride: Bool? = args.flags.contains("no-shell") ? false : nil
        if cmd == "boot-q64gl-local" {
            try await s.startLocalQ64GL()
        } else {
            try await s.start(shellOverride: shellOverride)
        }
        print("started \(d.name): pid \(s.pid ?? 0)\(s.bluetoothPort.map { ", Bluetooth bridge 127.0.0.1:\($0)" } ?? "")")
        d = library.device(d.id) ?? d
        if d.options.shell {
            for _ in 0..<1200 {
                if case .injecting = s.shell { try await Task.sleep(nanoseconds: 100_000_000) } else { break }
            }
            switch s.shell {
            case .ready(let pid): print("shell: nsh pid \(pid)")
            case .failed(let m): print("shell: failed: \(m)")
            default: print("shell: \(s.shell)")
            }
        }

    case "shutdown":
        let d = device()
        let s = await session(for: d, library, channels: [.qmp])
        guard s.state.isActive else { fail("\(d.name) is not running") }
        try await s.shutdown()
        guard s.state == .stopped else { fail("QEMU did not confirm shutdown") }
        print("shut down \(d.name)")

    case "screenshot":
        let d = device()
        guard args.positional.count > 1 else { fail("missing FILE") }
        let output = URL(fileURLWithPath: args.positional[1])
        try library.validateHostOutputDestination(output)
        let s = await session(for: d, library, channels: [.vnc])
        guard s.state.isActive else { fail("\(d.name) is not running") }
        await waitForScreen(s)
        guard let png = s.screenshotPNG() else { fail("no screen") }
        try png.write(to: output)
        print("\(s.latestFrame.map { "\($0.width)x\($0.height)" } ?? "") -> \(args.positional[1])")

    case "view":
        let d = device()
        let s = await session(for: d, library, channels: [.vnc, .qmp])
        guard s.state.isActive else { fail("\(d.name) is not running") }
        await waitForScreen(s)
        guard s.latestFrame != nil else { fail("no screen") }
        try await view(s, profile: library.profile(d.profileID), title: d.name,
                       halfBlocks: args.flags.contains("blocks"))
        if !s.state.isActive { print("\(d.name) shut down") }

    case "tap", "swipe":
        let d = device()
        let n = args.positional.dropFirst().compactMap(Double.init)
        #if os(Windows)
        let touchChannels: DeviceSession.AttachChannels = [.vnc, .qmp]
        #else
        let touchChannels: DeviceSession.AttachChannels = [.vnc]
        #endif
        let s = await session(for: d, library, channels: touchChannels)
        guard s.state.isActive else { fail("\(d.name) is not running") }
        await waitForScreen(s)
        if cmd == "tap" {
            guard n.count >= 2 else { fail("tap DEVICE X Y") }
            s.touch(x: Int(n[0]), y: Int(n[1]), down: true)
            try await Task.sleep(nanoseconds: 100_000_000)
            s.touch(x: Int(n[0]), y: Int(n[1]), down: false)
        } else {
            guard n.count >= 4 else { fail("swipe DEVICE X0 Y0 X1 Y1 [MS]") }
            let ms = n.count > 4 ? n[4] : 300
            let steps = 12
            s.touch(x: Int(n[0]), y: Int(n[1]), down: true)
            for i in 1...steps {
                try await Task.sleep(nanoseconds: UInt64(ms / Double(steps) * 1e6))
                let t = Double(i) / Double(steps)
                s.touch(x: Int(n[0] + (n[2] - n[0]) * t), y: Int(n[1] + (n[3] - n[1]) * t), down: true)
            }
            s.touch(x: Int(n[2]), y: Int(n[3]), down: false)
        }
        try await Task.sleep(nanoseconds: 100_000_000)

    case "button":
        let d = device()
        guard args.positional.count > 1 else { fail("missing QCODE") }
        let s = await session(for: d, library, channels: [.qmp])
        guard s.state.isActive else { fail("\(d.name) is not running") }
        await s.press(args.positional[1], duration: Double(args.value("hold") ?? "0.12") ?? 0.12)

    case "battery":
        let d = device()
        let s = await session(for: d, library, channels: [.qmp])
        var state = d.options.battery ?? BatteryState()
        if s.state.isActive, let live = await s.refreshBattery() { state = live }
        let change = args.positional.count > 1 || args.flags.contains("charging") || args.flags.contains("discharging")
        if change {
            if args.positional.count > 1 {
                guard let level = Int(args.positional[1].trimmingCharacters(in: CharacterSet(charactersIn: "%"))),
                      (0...100).contains(level) else { fail("LEVEL is a percentage, 0..100") }
                state.level = level
            }
            if args.flags.contains("charging") { state.charging = true }
            if args.flags.contains("discharging") { state.charging = false }
            try await s.setBattery(state)
        }
        print("\(state.level)% \(state.charging ? "charging" : "on battery")\(s.state.isActive ? "" : " (applies at next boot)")")

    case "sh":
        let d = device()
        let command = args.positional.dropFirst().joined(separator: " ")
        guard !command.isEmpty else { fail("missing COMMAND") }
        let s = await session(for: d, library, channels: [.console])
        guard s.state.isActive else { fail("\(d.name) is not running") }
        guard s.consoleConnected else { fail("the console is in use (Mirage holds it?)") }
        let out = try await s.execute(command, timeout: Double(args.value("timeout") ?? "15") ?? 15)
        print(out)

    case "fs":
        let sub = args.positional.first ?? ""
        let pos = Array(args.positional.dropFirst())
        guard let d = pos.first.flatMap({ library.findDevice($0) }) else { fail("missing or unknown DEVICE") }
        guard let profile = library.profile(d.profileID) else { fail("no profile \(d.profileID)") }
        let needConsole = sub != "volumes" && pos.count >= 2 && pos[1] == "live"
        let s = await session(for: d, library, channels: needConsole ? [.console] : [])
        if sub == "volumes" {
            if s.state.isActive {
                print("live       /        the running device's file tree (NSH)")
                return
            }
            for v in try DeviceFiles.offlineVolumes(library: library, deviceID: d.id) {
                let flags = (v.writable ? "rw" : "ro") + (v.replaceable ? ", replaceable" : "")
                print(String(format: "%-12@ %-18@ %-7@ %6lld MiB  %@", v.name as NSString, (v.mountPoint ?? "-") as NSString,
                             v.format.rawValue as NSString, v.size >> 20, flags as NSString))
            }
            return
        }
        guard pos.count >= 2 else { fail("fs \(sub) DEVICE VOLUME ...") }
        let volumeName = pos[1]
        let progress = ProgressLine()
        let execute: (GuestFileSystem) async throws -> Void = { fs in
            switch sub {
            case "ls":
                for e in try await fs.list(pos.count > 2 ? pos[2] : "/") {
                    print(String(format: "%@ %10lld  %@%@", (e.mode ?? (e.isDirectory ? "d---------" : "----------")) as NSString,
                                 e.size, e.name as NSString, e.isDirectory ? "/" : ""))
                }
            case "get":
                guard pos.count >= 3 else { fail("fs get DEVICE VOLUME PATH [OUT]") }
                let output: URL?
                if pos.count > 3 {
                    let destination = URL(fileURLWithPath: pos[3])
                    try library.validateHostOutputDestination(destination)
                    output = destination
                } else {
                    output = nil
                }
                let data = try await fs.read(pos[2]) { progress.update($0, pos[2]) }
                progress.done()
                if let output {
                    try data.write(to: output)
                } else {
                    FileHandle.standardOutput.write(data)
                }
            case "put":
                guard pos.count >= 4 else { fail("fs put DEVICE VOLUME FILE PATH") }
                let data = try Data(contentsOf: URL(fileURLWithPath: pos[2]))
                try await fs.write(pos[3], data: data) { progress.update($0, pos[3]) }
                progress.done()
            case "mkdir":
                guard pos.count >= 3 else { fail("fs mkdir DEVICE VOLUME PATH") }
                try await fs.createDirectory(pos[2])
            case "rm":
                guard pos.count >= 3 else { fail("fs rm DEVICE VOLUME PATH") }
                try await fs.remove(pos[2])
            case "mv":
                guard pos.count >= 4 else { fail("fs mv DEVICE VOLUME PATH NEWPATH") }
                try await fs.rename(pos[2], to: pos[3])
            default:
                fail("unknown fs command \(sub)")
            }
        }
        if volumeName == "live" {
            guard s.state.isActive else { fail("\(d.name) is not running") }
            guard s.consoleConnected else { fail("the console is in use (Mirage holds it?)") }
            let shell = ShellFileSystem(session: s, unstatable: DeviceFiles.unstatableDirectories(profile: profile))
            try await shell.connect()
            try await execute(shell)
        } else {
            guard !s.state.isActive else { fail("\(d.name) is running; use the volume \"live\" or shut it down") }
            if sub == "replace" {
                guard pos.count >= 3 else { fail("fs replace DEVICE VOLUME IMAGE") }
                try DeviceFiles.replaceOfflineImage(library: library, deviceID: d.id,
                                                    volumeName: volumeName,
                                                    with: URL(fileURLWithPath: pos[2]))
                print("replaced \(volumeName)")
                return
            }
            try await DeviceFiles.withOfflineFileSystem(library: library, deviceID: d.id,
                                                        volumeName: volumeName, operation: execute)
        }

    case "console":
        let d = device()
        let paths = library.paths(for: d)
        guard let record = RuntimeRecord.live(at: paths.runtimeFile) else { fail("\(d.name) is not running") }
        let c = try await ConsoleConnection.connect(record.endpoints(paths).console, timeout: 3)
        #if os(Windows)
        // no raw console mode here: whole lines go to NSH, end of input quits
        print("connected to \(d.name), Ctrl-Z Enter quits")
        c.start(onData: { FileHandle.standardOutput.write($0) }, onClose: { exit(0) })
        while let line = readLine(strippingNewline: true) {
            c.send(Data((line + "\r").utf8))
        }
        #else
        var old = termios()
        tcgetattr(0, &old)
        var raw = old
        cfmakeraw(&raw)
        tcsetattr(0, TCSANOW, &raw)
        print("connected to \(d.name), Ctrl-] quits\r")
        let saved = old
        c.start(onData: { FileHandle.standardOutput.write($0) }, onClose: {
            var o = saved
            tcsetattr(0, TCSANOW, &o)
            exit(0)
        })
        while true {
            var buf = [UInt8](repeating: 0, count: 256)
            let n = read(0, &buf, buf.count)
            if n <= 0 { break }
            let chunk = Data(buf.prefix(n))
            if chunk.contains(0x1D) { break }
            c.send(chunk)
        }
        tcsetattr(0, TCSANOW, &old)
        print()
        #endif

    case "image":
        func profileArg(_ args: Args) -> DeviceProfile {
            guard let id = args.value("profile") else { return DeviceProfile.p67 }
            guard let p = DeviceProfile.builtins.first(where: { $0.id == id }) else { fail("unknown profile \(id)") }
            return p
        }
        let sub = args.positional.first ?? ""
        let pos = Array(args.positional.dropFirst())
        switch sub {
        case "nor":
            guard let out = pos.first, let size = args.value("size").flatMap({ Int($0.hasPrefix("0x") ? String($0.dropFirst(2)) : $0, radix: $0.hasPrefix("0x") ? 16 : 10) }) else {
                fail("image nor OUT --size BYTES --part main|sensor")
            }
            let part = args.value("part") == "sensor" ? DeviceProfile.q63.storage.factory : profileArg(args).storage.factory
            let url = URL(fileURLWithPath: out)
            var props: [FactoryIdentity.Property] = [
                .init(key: "ro.factory.did", value: args.value("did") ?? "1503000001"),
                .init(key: "ro.factory.psn", value: args.value("psn") ?? "QEMU15030000000001"),
                .init(key: "ro.factory.mac_bt", value: (args.value("mac") ?? "C0:FF:EE:15:03:01").uppercased()),
            ]
            for kv in args.options["prop"] ?? [] {
                let parts = kv.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { fail("--prop KEY=VALUE") }
                props.append(.init(key: String(parts[0]), value: String(parts[1])))
            }
            try ImageBuilder.buildStandaloneNOR(at: url, size: size, part: part,
                                                properties: props, library: library)
            print("\(out): factory.prop at 0x\(String(part.offset, radix: 16))")
        case "nand":
            guard let out = pos.first else { fail("image nand OUT [--profile ID] (--resource FILE | --system DIR)") }
            let profile = profileArg(args)
            guard let spec = profile.storage.nand else { fail("\(profile.id) has no NAND") }
            let p = ProgressLine()
            try ImageBuilder.buildStandaloneNAND(at: URL(fileURLWithPath: out), spec: spec,
                                                 resource: args.value("resource").map { URL(fileURLWithPath: $0) },
                                                 systemDir: args.value("system").map { URL(fileURLWithPath: $0) },
                                                 library: library) { p.update($0, $1) }
            p.done()
        case "emmc":
            guard pos.count >= 2 else { fail("image emmc OUT FIRMWARE_DIR") }
            let p = ProgressLine()
            try ImageBuilder.buildStandaloneEMMC(at: URL(fileURLWithPath: pos[0]),
                                                 spec: DeviceProfile.q63.storage.emmc!,
                                                 firmwareDirectory: URL(fileURLWithPath: pos[1]),
                                                 library: library) { p.update($0, $1) }
            p.done()
        case "gpt":
            guard let f = pos.first else { fail("image gpt FILE") }
            for part in try ImageBuilder.readStandaloneGPT(at: URL(fileURLWithPath: f), library: library) {
                print(String(format: "%-12@ 0x%09lx %6d MiB", part.name as NSString, part.offset, part.size >> 20))
            }
        default:
            fail("unknown image command \(sub)")
        }

    default:
        fail("unknown command \(cmd)\n\(usage)")
    }
}

@main
struct MirageCTL {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            fail(error.localizedDescription)
        }
        exit(0)
    }
}
