#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(ImageIO)
import ImageIO
#endif
import Foundation
import Testing
@testable import MirageKit

@Test func racetrackPanelsHaveSemicircularEnds() {
    for profile in [DeviceProfile.n66, .o66, .q66] {
        let screen = profile.screen
        #expect(screen.isRacetrack)
        #expect(screen.shape == .roundedRect)
        #expect(screen.cornerRadius == Double(screen.width) / 2)
    }
    #expect(DeviceProfile.n67.screen.cornerRadius == 48)
    for profile in [DeviceProfile.n67, .p67, .q63] {
        #expect(!profile.screen.isRacetrack)
    }
    var panel = DeviceProfile.o66.screen
    panel.cornerRadius -= 1
    #expect(!panel.isRacetrack)
}

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

@Test func softHashesMatchKnownDigests() {
    var s = SoftSHA256()
    s.update(data: Data("abc".utf8))
    #expect(hex(s.finalize()) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(hex(SoftSHA1.hash(data: Data("abc".utf8))) == "a9993e364706816aba3e25717850c26c9cd0d89d")
    #expect(hex(SoftSHA1.hash(data: Data())) == "da39a3ee5e6b4b0d3255bfef95601890afd80709")
}

#if canImport(CryptoKit)
@Test func softHashesMatchCryptoKit() {
    var rng = SystemRandomNumberGenerator()
    for n in [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000, 70_000] {
        let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
        var soft = SoftSHA256()
        var kit = CryptoKit.SHA256()
        // uneven chunks exercise the block buffer
        var off = 0
        var step = 1
        while off < n {
            let end = min(n, off + step)
            soft.update(data: data[off..<end])
            kit.update(data: data[off..<end])
            off = end
            step = step * 3 + 1
        }
        #expect(hex(soft.finalize()) == hex(kit.finalize()), "SHA-256 of \(n) bytes")
        #expect(hex(SoftSHA1.hash(data: data)) == hex(Insecure.SHA1.hash(data: data)), "SHA-1 of \(n) bytes")
    }
}
#endif

#if canImport(ImageIO)
@Test func pngWriterRoundTrips() throws {
    let w = 300, h = 250
    var px = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            px[i] = UInt8(x & 0xFF)          // B
            px[i + 1] = UInt8(y & 0xFF)      // G
            px[i + 2] = UInt8((x ^ y) & 0xFF) // R
        }
    }
    let frame = VNCClient.Frame(width: w, height: h, pixels: Data(px), sequence: 0)
    let png = try #require(PNGWriter.png(frame))
    let src = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(img.width == w && img.height == h)
    let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    let out = ctx.data!.assumingMemoryBound(to: UInt8.self)
    for (x, y) in [(0, 0), (17, 3), (299, 249), (128, 200)] {
        let i = (y * w + x) * 4
        #expect(out[i] == UInt8((x ^ y) & 0xFF) && out[i + 1] == UInt8(y & 0xFF) && out[i + 2] == UInt8(x & 0xFF))
    }
}
#endif

@Test func unixEndpointsKeepQEMUArguments() {
    let paths = DevicePaths(root: URL(fileURLWithPath: "/tmp/dev", isDirectory: true), shortID: "ABCD1234")
    let e = DeviceEndpoints.unix(paths)
    #expect(e.vnc.vncOption == "unix:\(paths.vncSocket.path)")
    #expect(e.qmp.serverOption == "unix:\(paths.qmpSocket.path),server=on,wait=off")
    #expect(e.qmpAux.serverOption == "unix:\(paths.runtime.appendingPathComponent("qmp-aux.sock").path),server=on,wait=off")
    #expect(e.console.chardevAddress == "path=\(paths.consoleSocket.path)")
    #expect(e.gdb.serverOption == "unix:\(paths.gdbSocket.path),server=on,wait=off")
}

@Test func unixSocketPathCapacityBoundarySelectsTransportForAllEndpoints() throws {
#if os(Windows)
    let paths = DevicePaths(root: URL(fileURLWithPath: "/fixture", isDirectory: true), shortID: "windows")
    let endpoints = try DeviceEndpoints.forHost(paths)
    let values = [endpoints.qmp, endpoints.qmpAux, endpoints.vnc,
                  endpoints.console, endpoints.gdb]
    let ports = values.compactMap { endpoint -> Int? in
        guard case .tcp(let port) = endpoint else { return nil }
        return port
    }
    #expect(ports.count == 5)
    #expect(Set(ports).count == 5)
    if case .tcp(let vnc) = endpoints.vnc {
        #expect((5900..<6000).contains(vnc))
    } else {
        Issue.record("Windows host endpoints must use loopback TCP")
    }
#else
    let capacity = DeviceEndpoints.unixSocketPathCapacity
    let suffixes = ["qmp.sock", "qmp-aux.sock", "vnc.sock", "console.sock", "gdb.sock"]
    let longestSuffix = suffixes.map { $0.utf8.count + 1 }.max()!

    for expectedLongestPath in [capacity - 1, capacity, capacity + 1] {
        let directoryLength = expectedLongestPath - longestSuffix
        let directoryPath = "/" + String(repeating: "r", count: directoryLength - 1)
        #expect(directoryPath.utf8.count + longestSuffix == expectedLongestPath)

        let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let endpoints = try DeviceEndpoints.forRuntimeDirectory(directory)
        let values = [endpoints.qmp, endpoints.qmpAux, endpoints.vnc,
                      endpoints.console, endpoints.gdb]

        if expectedLongestPath < capacity {
            let expected = suffixes.map { QEMUEndpoint.unix(directory.appendingPathComponent($0).path) }
            #expect(values == expected)
        } else {
            let ports = values.compactMap { endpoint -> Int? in
                guard case .tcp(let port) = endpoint else { return nil }
                return port
            }
            #expect(ports.count == 5)
            #expect(Set(ports).count == 5)
            if case .tcp(let vnc) = endpoints.vnc {
                #expect((5900..<6000).contains(vnc))
            } else {
                Issue.record("VNC must use loopback TCP when any Unix path reaches sun_path capacity")
            }
        }
    }

    // A multibyte directory name has one fewer character than UTF-8 bytes.
    // At the exact byte capacity this must choose TCP, not treat the path as
    // one character shorter and incorrectly keep Unix sockets.
    let multibyteDirectoryLength = capacity - longestSuffix
    let multibyteDirectoryPath = "/é" + String(repeating: "r", count: multibyteDirectoryLength - 3)
    let multibytePathnames = suffixes.map { "\(multibyteDirectoryPath)/\($0)" }
    #expect(multibytePathnames.map { $0.utf8.count }.max() == capacity)
    #expect(multibytePathnames.map { $0.count }.max() == capacity - 1)
    let multibyteEndpoints = try DeviceEndpoints.forRuntimeDirectory(
        URL(fileURLWithPath: multibyteDirectoryPath, isDirectory: true))
    #expect([multibyteEndpoints.qmp, multibyteEndpoints.qmpAux, multibyteEndpoints.vnc,
             multibyteEndpoints.console, multibyteEndpoints.gdb].allSatisfy {
        if case .tcp = $0 { return true }
        return false
    })

    // This is the runtime directory fixed by the Q64GL isolated-run plan.
    // Compute path lengths only; do not inspect or create the directory.
    let isolatedRuntime = URL(fileURLWithPath:
        "/private/var/folders/t1/v9t01g4j57vgxjkw587tnkvm0000gn/T/opencode/mirage-q64gl-run/Runtime/mirage-1b600659",
        isDirectory: true)
    let isolatedPaths = suffixes.map { isolatedRuntime.appendingPathComponent($0).path }
    #expect(isolatedPaths.map { $0.utf8.count }.max() == 119)
    let isolatedEndpoints = try DeviceEndpoints.forRuntimeDirectory(isolatedRuntime)
    #expect([isolatedEndpoints.qmp, isolatedEndpoints.qmpAux, isolatedEndpoints.vnc,
             isolatedEndpoints.console, isolatedEndpoints.gdb].allSatisfy {
        if case .tcp = $0 { return true }
        return false
    })

    let hostPaths = DevicePaths(root: URL(fileURLWithPath: "/fixture", isDirectory: true), shortID: "host")
    let hostSocketPaths = suffixes.map { hostPaths.runtime.appendingPathComponent($0).path }
    let hostRequiresTCP = hostSocketPaths.map { $0.utf8.count }.max()! >= capacity
    let hostEndpoints = try DeviceEndpoints.forHost(hostPaths)
    let hostValues = [hostEndpoints.qmp, hostEndpoints.qmpAux, hostEndpoints.vnc,
                      hostEndpoints.console, hostEndpoints.gdb]
    #expect(hostValues.allSatisfy { endpoint in
        if hostRequiresTCP, case .tcp = endpoint { return true }
        if !hostRequiresTCP, case .unix = endpoint { return true }
        return false
    })
#endif
}

@Test func loopbackEndpoints() throws {
    let e = try DeviceEndpoints.loopback()
    let ports = [e.qmp, e.qmpAux, e.vnc, e.console, e.gdb].map { ep -> Int in
        if case .tcp(let p) = ep { return p }
        return -1
    }
    #expect(Set(ports).count == 5 && !ports.contains(-1))
    if case .tcp(let vnc) = e.vnc {
        #expect((5900..<6000).contains(vnc))
        #expect(e.vnc.vncOption == "127.0.0.1:\(vnc - 5900)")
    }
    #expect(e.console.chardevAddress.hasPrefix("host=127.0.0.1,port="))
    let data = try JSONEncoder().encode(e)
    #expect(try JSONDecoder().decode(DeviceEndpoints.self, from: data) == e)
}

@Test func hostProcess() {
    let me = ProcessInfo.processInfo.processIdentifier
    #expect(HostProcess.isAlive(me))
    #expect(HostProcess.executablePath(me) != nil)
}
