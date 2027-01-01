import CLittleFS
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
import ucrt
#endif

/// Builds the backing images a device boots from. These are the Swift
/// versions of qemu-miwear's emu/mknor.py, emu/mksensornor.py,
/// emu/mknand.py and emu/mkemmc.py and produce the same bytes.
public enum ImageBuilder {
    public typealias Progress = @Sendable (Double, String) -> Void

    static let chunk = 4 << 20

    public static func buildStandaloneNOR(at url: URL, size: Int, part: FactoryPartition,
                                          properties: [FactoryIdentity.Property],
                                          library: MirageLibrary) throws {
        #if canImport(Darwin)
        guard size > 0 else { throw MirageError.invalid("NOR image size must be positive") }
        let factory = try factoryPartition(part, properties: properties)
        let (end, overflow) = part.offset.addingReportingOverflow(factory.count)
        guard part.offset >= 0, !overflow, end <= size else {
            throw MirageError.invalid("Factory partition does not fit the standalone NOR image")
        }
        try StandaloneImageAccess.withExclusiveOutput(at: url, library: library) { descriptor in
            let block = Data(repeating: 0xFF, count: chunk)
            var offset = 0
            while offset < size {
                let count = min(block.count, size - offset)
                try StandaloneImageAccess.writeAll(descriptor, data: block.prefix(count), offset: off_t(offset))
                offset += count
            }
            try StandaloneImageAccess.writeAll(descriptor, data: factory, offset: off_t(part.offset))
        }
        #elseif os(Windows)
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Standalone image operations cannot target managed device storage")
        }
        guard size > 0 else { throw MirageError.invalid("NOR image size must be positive") }
        try createErasedNOR(at: url, size: size)
        try writeFactory(into: url, part: part, properties: properties)
        #else
        throw MirageError.invalid("Standalone image access is unavailable on this platform")
        #endif
    }

    public static func buildStandaloneNAND(at url: URL, spec: NANDSpec, resource: URL?,
                                           systemDir: URL? = nil, library: MirageLibrary,
                                           progress: Progress? = nil) throws {
        #if canImport(Darwin)
        let staging = try StandaloneImageAccess.makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedResource = try resource.map {
            try StandaloneImageAccess.stageExternalFile($0, in: staging, name: "resource.bin", library: library)
        }
        let stagedSystem = try systemDir.map {
            try StandaloneImageAccess.stageExternalTree($0, in: staging, name: "system-input", library: library)
        }
        let generated = staging.appendingPathComponent("nand.img")
        try buildNAND(at: generated, spec: spec, resource: stagedResource,
                      systemDir: stagedSystem, progress: progress)
        try StandaloneImageAccess.publish(generated, at: url, library: library)
        #elseif os(Windows)
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Standalone image operations cannot target managed device storage")
        }
        try buildNAND(at: url, spec: spec, resource: resource, systemDir: systemDir, progress: progress)
        #else
        throw MirageError.invalid("Standalone image access is unavailable on this platform")
        #endif
    }

    public static func buildStandaloneEMMC(at url: URL, spec: EMMCSpec,
                                           firmwareDirectory: URL, library: MirageLibrary,
                                           progress: Progress? = nil) throws {
        #if canImport(Darwin)
        let staging = try StandaloneImageAccess.makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedFirmware = staging.appendingPathComponent("firmware", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedFirmware, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        for name in spec.romfs {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                throw MirageError.invalid("Invalid eMMC firmware partition name")
            }
            let source = firmwareDirectory.appendingPathComponent("vela_\(name).bin")
            try StandaloneImageAccess.copyExternalFile(source, to: stagedFirmware.appendingPathComponent(source.lastPathComponent),
                                                       library: library)
        }
        let generated = staging.appendingPathComponent("emmc.img")
        try buildEMMC(at: generated, spec: spec, firmwareDirectory: stagedFirmware, progress: progress)
        try StandaloneImageAccess.publish(generated, at: url, library: library)
        #elseif os(Windows)
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Standalone image operations cannot target managed device storage")
        }
        try buildEMMC(at: url, spec: spec, firmwareDirectory: firmwareDirectory, progress: progress)
        #else
        throw MirageError.invalid("Standalone image access is unavailable on this platform")
        #endif
    }

    public static func readStandaloneGPT(at url: URL, library: MirageLibrary) throws -> [GPTPartition] {
        try readStandaloneGPT(at: url, library: library, beforeRead: {})
    }

    static func readStandaloneGPT(at url: URL, library: MirageLibrary,
                                  beforeRead: () throws -> Void) throws -> [GPTPartition] {
        #if canImport(Darwin)
        let input = try StandaloneImageAccess.openExternalFile(url, library: library)
        defer { input.close() }
        var opened = stat()
        guard fstat(input.descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_size >= 0 else {
            throw MirageError.invalid("Standalone GPT input must be a regular file")
        }
        try beforeRead()
        var named = stat()
        let samePath = input.name.withCString {
            fstatat(input.parentDescriptor, $0, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                named.st_dev == opened.st_dev && named.st_ino == opened.st_ino
        }
        guard samePath else {
            throw MirageError.io("Standalone GPT input pathname changed during inspection")
        }
        return try readGPT(from: input.descriptor, imageSize: Int64(opened.st_size),
                           name: URL(fileURLWithPath: input.path).lastPathComponent)
        #elseif os(Windows)
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Standalone GPT inspection cannot target managed device storage")
        }
        try beforeRead()
        return try readGPT(url)
        #else
        throw MirageError.invalid("Standalone GPT access is unavailable on this platform")
        #endif
    }

    // MARK: - NOR

    /// An erased (0xFF) NOR image of `size` bytes.
    static func createErasedNOR(at url: URL, size: Int) throws {
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmp)
        defer { try? fh.close() }
        let block = Data(repeating: 0xFF, count: min(chunk, size))
        var left = size
        while left > 0 {
            let n = min(left, block.count)
            try fh.write(contentsOf: n == block.count ? block : block.prefix(n))
            left -= n
        }
        try fh.close()
        try replace(url, with: tmp)
    }

    /// Descriptor-only variant used for the private stage of a managed image
    /// transaction. It never reopens the image path.
    static func createErasedNOR(to descriptor: Int32, size: Int) throws {
        guard size > 0 else { throw MirageError.invalid("NOR image size must be positive") }
        try MirageFileIO.truncate(descriptor, size: Int64(size))
        let block = Data(repeating: 0xFF, count: min(chunk, size))
        var offset: Int64 = 0
        while offset < Int64(size) {
            let count = Int(min(Int64(block.count), Int64(size) - offset))
            try writeAll(to: descriptor, data: block.prefix(count), offset: offset)
            offset += Int64(count)
        }
    }

    static func writeAll(to descriptor: Int32, data: Data, offset: Int64) throws {
        try MirageFileIO.writeAll(descriptor, data: data, offset: offset)
    }

    /// The text of /factory.prop.
    public static func factoryProperties(identity: FactoryIdentity, binding: BindInfo) -> [FactoryIdentity.Property] {
        var props: [FactoryIdentity.Property] = [
            .init(key: "ro.factory.did", value: identity.did),
            .init(key: "ro.factory.psn", value: identity.serial),
            .init(key: "ro.factory.mac_bt", value: identity.bluetoothAddress.uppercased()),
        ]
        var seen = Set(props.map(\.key))
        for p in binding.properties + identity.extra where !seen.contains(p.key) {
            props.append(p)
            seen.insert(p.key)
        }
        return props
    }

    public static func factoryText(_ props: [FactoryIdentity.Property]) -> String {
        props.map { "\($0.key)=\($0.value)\n" }.joined()
    }

    /// The factory partition's bytes: a littlefs with /factory.prop, or the
    /// raw factory record for Band 9 / Band 10.
    public static func factoryPartition(_ part: FactoryPartition, properties: [FactoryIdentity.Property]) throws -> Data {
        if part.isRawInfo {
            return try RawInfo.partition(part, properties: properties)
        }
        if part.isP65Record {
            return try P65Record.partition(part, properties: properties)
        }
        let text = Data(factoryText(properties).utf8)
        var image = Data(count: part.size)
        var geo = geometry(part)
        let err: Int32 = image.withUnsafeMutableBytes { img in
            text.withUnsafeBytes { t in
                "/factory.prop".withCString { p1 in
                    "/factory.prop.bkup".withCString { p2 in
                        var files = [
                            mlfs_file(path: p1, data: t.baseAddress, size: t.count),
                            mlfs_file(path: p2, data: t.baseAddress, size: t.count),
                        ]
                        return mlfs_build(img.baseAddress, &geo, &files, files.count)
                    }
                }
            }
        }
        guard err == 0 else { throw MirageError.io("littlefs format failed (\(err))") }
        return image
    }

    /// Writes the factory partition into an existing NOR image in place.
    static func writeFactory(into nor: URL, part: FactoryPartition, properties: [FactoryIdentity.Property]) throws {
        let data = try factoryPartition(part, properties: properties)
        let fh = try FileHandle(forUpdating: nor)
        defer { try? fh.close() }
        let size = try fh.seekToEnd()
        guard UInt64(part.offset + part.size) <= size else {
            throw MirageError.io("\(nor.lastPathComponent) is too small for the factory partition")
        }
        try fh.seek(toOffset: UInt64(part.offset))
        try fh.write(contentsOf: data)
    }

    static func writeFactory(into descriptor: Int32, imageSize: Int64,
                             part: FactoryPartition, properties: [FactoryIdentity.Property]) throws {
        let data = try factoryPartition(part, properties: properties)
        let (end, overflow) = part.offset.addingReportingOverflow(data.count)
        guard part.offset >= 0, !overflow, Int64(end) <= imageSize else {
            throw MirageError.io("Managed image descriptor is too small for the factory partition")
        }
        try writeAll(to: descriptor, data: data, offset: Int64(part.offset))
    }

    /// Reads /factory.prop back out of a NOR image.
    static func readFactory(from nor: URL, part: FactoryPartition) throws -> [FactoryIdentity.Property] {
        let fh = try FileHandle(forReadingFrom: nor)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(part.offset))
        guard let region = try fh.read(upToCount: part.size), region.count == part.size else {
            throw MirageError.io("\(nor.lastPathComponent) is too small for the factory partition")
        }
        return try readFactoryRegion(region, part: part, name: nor.lastPathComponent)
    }

    static func readFactory(from descriptor: Int32, part: FactoryPartition) throws -> [FactoryIdentity.Property] {
        guard part.offset >= 0, part.size > 0 else {
            throw MirageError.invalid("Factory partition bounds are invalid")
        }
        let region = try MirageFileIO.readAll(descriptor, offset: Int64(part.offset), count: part.size)
        guard region.count == part.size else {
            throw MirageError.io("Factory image is too small for the configured partition")
        }
        return try readFactoryRegion(region, part: part, name: "managed image")
    }

    private static func readFactoryRegion(_ region: Data, part: FactoryPartition,
                                          name: String) throws -> [FactoryIdentity.Property] {
        if part.isRawInfo {
            return try RawInfo.properties(in: region)
        }
        if part.isP65Record {
            return try P65Record.properties(in: region)
        }
        var geo = geometry(part)
        var out = [UInt8](repeating: 0, count: 64 << 10)
        let n = region.withUnsafeBytes { img in
            mlfs_read(img.baseAddress, &geo, "/factory.prop", &out, out.count)
        }
        guard n >= 0 else {
            throw MirageError.io(n == -84 ? "No factory filesystem in \(name)"
                                          : "littlefs read failed (\(n))")
        }
        let text = String(decoding: out.prefix(Int(n)), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).compactMap { line -> FactoryIdentity.Property? in
            let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { return nil }
            return FactoryIdentity.Property(key: String(kv[0]), value: String(kv[1]))
        }
    }

    static func geometry(_ part: FactoryPartition) -> mlfs_geometry {
        mlfs_geometry(block_size: UInt32(part.blockSize), block_count: UInt32(part.blockCount),
                      read_size: UInt32(part.ioSize), prog_size: UInt32(part.ioSize),
                      name_max: UInt32(part.nameMax), disk_version: part.diskVersion)
    }

    // MARK: - NAND

    /// Page-major SPI NAND image (page data, then OOB, per page; erased =
    /// 0xFF) with the resource romfs at the start of the resource partition.
    static func buildNAND(at url: URL, spec: NANDSpec, resource: URL?, systemDir: URL? = nil,
                          progress: Progress? = nil) throws {
        if let systemPages = spec.systemPages {
            guard let systemDir else {
                throw MirageError.invalid("The /system partition needs the firmware package's files")
            }
            try buildSystemNAND(at: url, spec: spec, systemPages: systemPages,
                                files: try Yaffs2.systemFiles(in: systemDir), progress: progress)
            return
        }
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let out = try FileHandle(forWritingTo: tmp)
        defer { try? out.close() }
        let res = try resource.map { try FileHandle(forReadingFrom: $0) }
        defer { try? res?.close() }
        let resSize = try resource.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int ?? 0 } ?? 0
        guard resSize <= spec.resourcePages * spec.pageSize else {
            throw MirageError.invalid("The resource image (\(resSize) bytes) does not fit the \(spec.resourcePages)-page resource partition")
        }
        let resPages = (resSize + spec.pageSize - 1) / spec.pageSize
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize + spec.oobSize)
        let erasedBlock = Data(repeating: 0xFF, count: (spec.pageSize + spec.oobSize) * spec.pagesPerBlock)
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        var pending = Data()
        pending.reserveCapacity(chunk + erasedBlock.count)
        for blk in 0..<spec.blocks {
            if blk % 64 == 0 {
                try Task.checkCancellation()
                progress?(Double(blk) / Double(spec.blocks), "Writing NAND")
            }
            let first = blk * spec.pagesPerBlock
            if first + spec.pagesPerBlock <= spec.resourceFirstPage || first >= spec.resourceFirstPage + resPages {
                pending.append(erasedBlock)
            } else {
                for row in first..<(first + spec.pagesPerBlock) {
                    let p = row - spec.resourceFirstPage
                    if p >= 0 && p < resPages, let res {
                        var page = try res.read(upToCount: spec.pageSize) ?? Data()
                        if page.count < spec.pageSize {
                            page.append(Data(repeating: 0xFF, count: spec.pageSize - page.count))
                        }
                        pending.append(page)
                        pending.append(oob)
                    } else {
                        pending.append(erasedPage)
                    }
                }
            }
            if pending.count >= chunk {
                try out.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try out.write(contentsOf: pending)
        try out.close()
        try replace(url, with: tmp)
        progress?(1, "NAND ready")
    }

    /// Writes the yaffs2 /system partition at page 0 and erases the rest of
    /// the image, the way a freshly formatted device has it.
    static func buildSystemNAND(at url: URL, spec: NANDSpec, systemPages: Int,
                                files: [Yaffs2.File], progress: Progress?) throws {
        let need = try Yaffs2.pageCount(files)
        guard need <= systemPages else {
            throw MirageError.invalid("/system needs \(need) pages, the partition has \(systemPages)")
        }
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let out = try FileHandle(forWritingTo: tmp)
        defer { try? out.close() }
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize) + oob
        let totalPages = spec.blocks * spec.pagesPerBlock
        var pending = Data()
        pending.reserveCapacity(chunk + erasedPage.count)
        try Yaffs2.forEachPage(files) { page in
            pending.append(page)
            pending.append(oob)
            if pending.count >= chunk {
                try out.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        for p in need..<totalPages {
            if p % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(p) / Double(totalPages), "Writing NAND")
            }
            pending.append(erasedPage)
            if pending.count >= chunk {
                try out.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try out.write(contentsOf: pending)
        try out.close()
        try replace(url, with: tmp)
        progress?(1, "NAND ready")
    }

    /// Rewrites the /system partition of an existing NAND image on a firmware
    /// change. The partition is erased first so no page of the old tree is
    /// left behind; /data is not touched.
    static func updateSystemNAND(at url: URL, spec: NANDSpec, systemDir: URL, progress: Progress? = nil) throws {
        guard let systemPages = spec.systemPages else {
            throw MirageError.invalid("This NAND layout has no yaffs /system partition")
        }
        let files = try Yaffs2.systemFiles(in: systemDir)
        let need = try Yaffs2.pageCount(files)
        guard need <= systemPages else {
            throw MirageError.invalid("/system needs \(need) pages, the partition has \(systemPages)")
        }
        let fh = try FileHandle(forUpdating: url)
        defer { try? fh.close() }
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize) + oob
        try fh.seek(toOffset: 0)
        var pending = Data()
        try Yaffs2.forEachPage(files) { page in
            pending.append(page)
            pending.append(oob)
            if pending.count >= chunk {
                try fh.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        for p in need..<systemPages {
            if p % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(p) / Double(systemPages), "Updating /system")
            }
            pending.append(erasedPage)
            if pending.count >= chunk {
                try fh.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try fh.write(contentsOf: pending)
        progress?(1, "/system updated")
    }

    /// Rewrites only the resource partition of an existing NAND image (a
    /// firmware update), leaving /data and the other partitions alone.
    static func updateNANDResource(at url: URL, spec: NANDSpec, resource: URL, progress: Progress? = nil) throws {
        let resSize = (try FileManager.default.attributesOfItem(atPath: resource.path)[.size] as? Int) ?? 0
        guard resSize <= spec.resourcePages * spec.pageSize else {
            throw MirageError.invalid("The resource image does not fit the resource partition")
        }
        let fh = try FileHandle(forUpdating: url)
        defer { try? fh.close() }
        let res = try FileHandle(forReadingFrom: resource)
        defer { try? res.close() }
        let stride = spec.pageSize + spec.oobSize
        try fh.seek(toOffset: UInt64(spec.resourceFirstPage * stride))
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        var pending = Data()
        for p in 0..<spec.resourcePages {
            if p % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(p) / Double(spec.resourcePages), "Updating resource partition")
            }
            var page = try res.read(upToCount: spec.pageSize) ?? Data()
            if page.count < spec.pageSize {
                page.append(Data(repeating: 0xFF, count: spec.pageSize - page.count))
            }
            pending.append(page)
            pending.append(oob)
            if pending.count >= chunk {
                try fh.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try fh.write(contentsOf: pending)
        progress?(1, "Resource partition updated")
    }

    /// Builds a complete NAND image through an already-open managed stage.
    static func buildNAND(to descriptor: Int32, spec: NANDSpec, resource: URL?,
                          systemDir: URL? = nil, progress: Progress? = nil) throws {
        guard spec.imageSize > 0 else {
            throw MirageError.invalid("NAND image size must be positive")
        }
        try MirageFileIO.truncate(descriptor, size: Int64(spec.imageSize))
        if let systemPages = spec.systemPages {
            guard let systemDir else {
                throw MirageError.invalid("The /system partition needs the firmware package's files")
            }
            try buildSystemNAND(to: descriptor, spec: spec, systemPages: systemPages,
                                files: try Yaffs2.systemFiles(in: systemDir), progress: progress)
            return
        }
        let output = ManagedDescriptorWriter(descriptor: descriptor)
        try output.seek(toOffset: 0)

        let input = try resource.map { try FileHandle(forReadingFrom: $0) }
        defer { try? input?.close() }
        let resourceSize = try resource.map {
            (try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int) ?? 0
        } ?? 0
        guard resourceSize <= spec.resourcePages * spec.pageSize else {
            throw MirageError.invalid("The resource image (\(resourceSize) bytes) does not fit the resource partition")
        }
        let resourcePages = (resourceSize + spec.pageSize - 1) / spec.pageSize
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize + spec.oobSize)
        let erasedBlock = Data(repeating: 0xFF,
                               count: (spec.pageSize + spec.oobSize) * spec.pagesPerBlock)
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        var pending = Data()
        pending.reserveCapacity(chunk + erasedBlock.count)
        for block in 0..<spec.blocks {
            if block % 64 == 0 {
                try Task.checkCancellation()
                progress?(Double(block) / Double(spec.blocks), "Writing NAND")
            }
            let first = block * spec.pagesPerBlock
            if first + spec.pagesPerBlock <= spec.resourceFirstPage ||
                first >= spec.resourceFirstPage + resourcePages {
                pending.append(erasedBlock)
            } else {
                for row in first..<(first + spec.pagesPerBlock) {
                    let page = row - spec.resourceFirstPage
                    if page >= 0, page < resourcePages, let input {
                        var bytes = try input.read(upToCount: spec.pageSize) ?? Data()
                        if bytes.count < spec.pageSize {
                            bytes.append(Data(repeating: 0xFF, count: spec.pageSize - bytes.count))
                        }
                        pending.append(bytes)
                        pending.append(oob)
                    } else {
                        pending.append(erasedPage)
                    }
                }
            }
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try output.write(contentsOf: pending)
        progress?(1, "NAND ready")
    }

    static func buildSystemNAND(to descriptor: Int32, spec: NANDSpec, systemPages: Int,
                                files: [Yaffs2.File], progress: Progress?) throws {
        let requiredPages = try Yaffs2.pageCount(files)
        guard requiredPages <= systemPages else {
            throw MirageError.invalid("/system needs \(requiredPages) pages, the partition has \(systemPages)")
        }
        let output = ManagedDescriptorWriter(descriptor: descriptor)
        try output.seek(toOffset: 0)
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize) + oob
        let totalPages = spec.blocks * spec.pagesPerBlock
        var pending = Data()
        pending.reserveCapacity(chunk + erasedPage.count)
        try Yaffs2.forEachPage(files) { page in
            pending.append(page)
            pending.append(oob)
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        for page in requiredPages..<totalPages {
            if page % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(page) / Double(totalPages), "Writing NAND")
            }
            pending.append(erasedPage)
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try output.write(contentsOf: pending)
        progress?(1, "NAND ready")
    }

    static func updateSystemNAND(at descriptor: Int32, spec: NANDSpec,
                                 systemDir: URL, progress: Progress? = nil) throws {
        guard let systemPages = spec.systemPages else {
            throw MirageError.invalid("This NAND layout has no yaffs /system partition")
        }
        let files = try Yaffs2.systemFiles(in: systemDir)
        let requiredPages = try Yaffs2.pageCount(files)
        guard requiredPages <= systemPages else {
            throw MirageError.invalid("/system needs \(requiredPages) pages, the partition has \(systemPages)")
        }
        let output = ManagedDescriptorWriter(descriptor: descriptor)
        try output.seek(toOffset: 0)
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        let erasedPage = Data(repeating: 0xFF, count: spec.pageSize) + oob
        var pending = Data()
        try Yaffs2.forEachPage(files) { page in
            pending.append(page)
            pending.append(oob)
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        for page in requiredPages..<systemPages {
            if page % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(page) / Double(systemPages), "Updating /system")
            }
            pending.append(erasedPage)
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try output.write(contentsOf: pending)
        progress?(1, "/system updated")
    }

    static func updateNANDResource(at descriptor: Int32, spec: NANDSpec,
                                   resource: URL, progress: Progress? = nil) throws {
        let resourceSize = (try FileManager.default.attributesOfItem(atPath: resource.path)[.size] as? Int) ?? 0
        guard resourceSize <= spec.resourcePages * spec.pageSize else {
            throw MirageError.invalid("The resource image does not fit the resource partition")
        }
        let input = try FileHandle(forReadingFrom: resource)
        defer { try? input.close() }
        let output = ManagedDescriptorWriter(descriptor: descriptor)
        let stride = spec.pageSize + spec.oobSize
        try output.seek(toOffset: UInt64(spec.resourceFirstPage * stride))
        let oob = Data(repeating: 0xFF, count: spec.oobSize)
        var pending = Data()
        for page in 0..<spec.resourcePages {
            if page % 4096 == 0 {
                try Task.checkCancellation()
                progress?(Double(page) / Double(spec.resourcePages), "Updating resource partition")
            }
            var bytes = try input.read(upToCount: spec.pageSize) ?? Data()
            if bytes.count < spec.pageSize {
                bytes.append(Data(repeating: 0xFF, count: spec.pageSize - bytes.count))
            }
            pending.append(bytes)
            pending.append(oob)
            if pending.count >= chunk {
                try output.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try output.write(contentsOf: pending)
        progress?(1, "Resource partition updated")
    }

    // MARK: - eMMC

    public struct GPTPartition: Sendable, Hashable {
        public var name: String
        public var offset: Int
        public var size: Int
        public var source: URL?
    }

    static let sector = 512
    static let align = 1 << 20
    static let basicData = Foundation.UUID(uuidString: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")!
    static let namespace = Foundation.UUID(uuidString: "6F8A3C8E-1B70-4D2E-9A5E-0E3B7D1C1700")!

    /// Partition plan for an eMMC: every romfs image aligned to 1 MiB, then
    /// the blank partitions the firmware formats on first mount.
    static func emmcLayout(spec: EMMCSpec, firmwareDirectory dir: URL) throws -> [GPTPartition] {
        var parts: [GPTPartition] = []
        var off = align
        for name in spec.romfs {
            let src = dir.appendingPathComponent("vela_\(name).bin")
            guard let size = try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int else {
                throw MirageError.notFound("The firmware has no vela_\(name).bin")
            }
            let n = (size + align - 1) / align * align
            parts.append(.init(name: name, offset: off, size: n, source: src))
            off += n
        }
        for b in spec.blank {
            parts.append(.init(name: b.name, offset: off, size: b.mib << 20, source: nil))
            off += b.mib << 20
        }
        let nsect = (spec.sizeGiB << 30) / sector
        guard off <= (nsect - 34) * sector else {
            throw MirageError.invalid("The partitions need \(off >> 20) MiB, more than the \(spec.sizeGiB) GiB eMMC")
        }
        return parts
    }

    /// GPT eMMC image (sparse), romfs partitions filled from the firmware.
    static func buildEMMC(at url: URL, spec: EMMCSpec, firmwareDirectory dir: URL, progress: Progress? = nil) throws {
        let parts = try emmcLayout(spec: spec, firmwareDirectory: dir)
        let size = spec.sizeGiB << 30
        let nsect = size / sector
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmp)
        defer { try? fh.close() }
        try fh.truncate(atOffset: UInt64(size))

        var table = Data()
        for p in parts {
            table.append(gptEntry(name: p.name, first: p.offset / sector, last: (p.offset + p.size) / sector - 1))
        }
        table.append(Data(count: 128 * 128 - table.count))
        let tcrc = crc32(table)
        let disk = uuid5(namespace, "disk")

        var mbr = Data(count: sector)
        let lastLBA = UInt32(min(nsect - 1, 0xFFFF_FFFF))
        mbr.replaceSubrange(446..<462, with: [0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF] + le32(1) + le32(lastLBA))
        mbr[510] = 0x55
        mbr[511] = 0xAA
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: mbr)
        try fh.write(contentsOf: gptHeader(my: 1, alt: nsect - 1, first: 34, last: nsect - 34, entries: 2, crc: tcrc, disk: disk))
        try fh.write(contentsOf: table)
        try fh.seek(toOffset: UInt64((nsect - 33) * sector))
        try fh.write(contentsOf: table)
        try fh.write(contentsOf: gptHeader(my: nsect - 1, alt: 1, first: 34, last: nsect - 34, entries: nsect - 33, crc: tcrc, disk: disk))

        try writePartitions(parts, into: fh, progress: progress)
        try fh.close()
        try replace(url, with: tmp)
        progress?(1, "eMMC ready")
    }

    /// Builds a sparse GPT image through an open managed-image stage.
    static func buildEMMC(to descriptor: Int32, spec: EMMCSpec,
                          firmwareDirectory dir: URL, progress: Progress? = nil) throws {
        let parts = try emmcLayout(spec: spec, firmwareDirectory: dir)
        let (size, overflow) = spec.sizeGiB.multipliedReportingOverflow(by: 1 << 30)
        guard !overflow, size > 0 else { throw MirageError.invalid("Invalid eMMC image size") }
        let nsect = size / sector
        try MirageFileIO.truncate(descriptor, size: Int64(size), sparse: true)
        let output = ManagedDescriptorWriter(descriptor: descriptor)

        var table = Data()
        for partition in parts {
            table.append(gptEntry(name: partition.name,
                                  first: partition.offset / sector,
                                  last: (partition.offset + partition.size) / sector - 1))
        }
        table.append(Data(count: 128 * 128 - table.count))
        let tableCRC = crc32(table)
        let disk = uuid5(namespace, "disk")
        var mbr = Data(count: sector)
        let lastLBA = UInt32(min(nsect - 1, 0xFFFF_FFFF))
        mbr.replaceSubrange(446..<462,
                            with: [0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF] + le32(1) + le32(lastLBA))
        mbr[510] = 0x55
        mbr[511] = 0xAA
        try output.seek(toOffset: 0)
        try output.write(contentsOf: mbr)
        try output.write(contentsOf: gptHeader(my: 1, alt: nsect - 1, first: 34,
                                               last: nsect - 34, entries: 2,
                                               crc: tableCRC, disk: disk))
        try output.write(contentsOf: table)
        try output.seek(toOffset: UInt64((nsect - 33) * sector))
        try output.write(contentsOf: table)
        try output.write(contentsOf: gptHeader(my: nsect - 1, alt: 1, first: 34,
                                               last: nsect - 34, entries: nsect - 33,
                                               crc: tableCRC, disk: disk))
        try writePartitions(parts, into: output, progress: progress)
        progress?(1, "eMMC ready")
    }

    /// Rewrites the romfs partitions of an existing eMMC image from another
    /// firmware when they fit the existing layout (user data survives);
    /// returns false when the layout changed and a rebuild is needed.
    static func updateEMMC(at url: URL, spec: EMMCSpec, firmwareDirectory dir: URL, progress: Progress? = nil) throws -> Bool {
        let current = try readGPT(url)
        let wanted = try emmcLayout(spec: spec, firmwareDirectory: dir)
        var plan: [GPTPartition] = []
        for p in wanted where p.source != nil {
            guard let have = current.first(where: { $0.name == p.name }), have.size >= p.size else { return false }
            plan.append(.init(name: p.name, offset: have.offset, size: have.size, source: p.source))
        }
        let fh = try FileHandle(forUpdating: url)
        defer { try? fh.close() }
        try writePartitions(plan, into: fh, progress: progress, zeroTail: true)
        progress?(1, "Firmware partitions updated")
        return true
    }

    static func canUpdateEMMC(from descriptor: Int32, imageSize: Int64,
                              spec: EMMCSpec, firmwareDirectory dir: URL) throws -> Bool {
        let current = try readGPT(from: descriptor, imageSize: imageSize)
        let wanted = try emmcLayout(spec: spec, firmwareDirectory: dir)
        return wanted.filter { $0.source != nil }.allSatisfy { partition in
            current.first(where: { $0.name == partition.name }).map { $0.size >= partition.size } ?? false
        }
    }

    static func updateEMMC(at descriptor: Int32, imageSize: Int64,
                           spec: EMMCSpec, firmwareDirectory dir: URL,
                           progress: Progress? = nil) throws -> Bool {
        let current = try readGPT(from: descriptor, imageSize: imageSize)
        let wanted = try emmcLayout(spec: spec, firmwareDirectory: dir)
        var plan: [GPTPartition] = []
        for partition in wanted where partition.source != nil {
            guard let existing = current.first(where: { $0.name == partition.name }),
                  existing.size >= partition.size else { return false }
            plan.append(.init(name: partition.name, offset: existing.offset,
                              size: existing.size, source: partition.source))
        }
        let output = ManagedDescriptorWriter(descriptor: descriptor)
        try writePartitions(plan, into: output, progress: progress, zeroTail: true)
        progress?(1, "Firmware partitions updated")
        return true
    }

    static func writePartitions<W: ImageWriter>(_ parts: [GPTPartition], into fh: W, progress: Progress?, zeroTail: Bool = false) throws {
        let total = parts.compactMap { p in p.source.map { _ in p.size } }.reduce(0, +)
        var done = 0
        for p in parts {
            guard let src = p.source else { continue }
            let s = try FileHandle(forReadingFrom: src)
            defer { try? s.close() }
            try fh.seek(toOffset: UInt64(p.offset))
            var written = 0
            while let buf = try s.read(upToCount: chunk), !buf.isEmpty {
                try Task.checkCancellation()
                try fh.write(contentsOf: buf)
                written += buf.count
                progress?(Double(done + written) / Double(max(total, 1)), "Writing \(p.name)")
            }
            if zeroTail && written < p.size {
                let zeros = Data(count: min(chunk, p.size - written))
                var left = p.size - written
                while left > 0 {
                    let n = min(left, zeros.count)
                    try fh.write(contentsOf: zeros.prefix(n))
                    left -= n
                }
            }
            done += p.size
        }
    }

    /// The partitions in an eMMC image's primary GPT.
    static func readGPT(_ url: URL) throws -> [GPTPartition] {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        return try readGPT(from: fh, imageSize: Int64(try fh.seekToEnd()),
                           name: url.lastPathComponent)
    }

    static func readGPT(from handle: FileHandle, imageSize: Int64,
                        name: String = "managed image") throws -> [GPTPartition] {
        #if os(Windows)
        let saved = try handle.offset()
        defer { try? handle.seek(toOffset: saved) }
        return try parseGPT(imageSize: imageSize, name: name) { count, offset in
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw MirageError.io("Cannot read GPT data from \(name)")
            }
            return data
        }
        #else
        return try readGPT(from: handle.fileDescriptor, imageSize: imageSize, name: name)
        #endif
    }

    static func readGPT(from descriptor: Int32, imageSize: Int64,
                        name: String = "managed image") throws -> [GPTPartition] {
        try parseGPT(imageSize: imageSize, name: name) { count, offset in
            try MirageFileIO.readAll(descriptor, offset: Int64(offset), count: count)
        }
    }

    private static func parseGPT(imageSize: Int64, name: String,
                                 readBlock: (Int, UInt64) throws -> Data) throws -> [GPTPartition] {
        func readExactly(_ count: Int, at offset: UInt64) throws -> Data {
            guard count >= 0, offset <= UInt64(Int64.max),
                  UInt64(count) <= UInt64(imageSize) - min(offset, UInt64(imageSize)) else {
                throw MirageError.io("GPT range is outside \(name)")
            }
            let data = try readBlock(count, offset)
            guard data.count == count else { throw MirageError.io("Cannot read GPT data from \(name)") }
            return data
        }

        guard imageSize >= Int64(2 * sector) else { throw MirageError.io("\(name) has no GPT") }
        let hdr = try readExactly(92, at: UInt64(sector))
        guard hdr.prefix(8) == Data("EFI PART".utf8) else {
            throw MirageError.io("\(name) has no GPT")
        }
        let lba = hdr.u64(72), count = Int(hdr.u32(80)), esize = Int(hdr.u32(84))
        guard count >= 0, esize >= 128, esize <= 4096,
              count <= 131_072,
              count.multipliedReportingOverflow(by: esize).overflow == false else {
            throw MirageError.io("\(name) has invalid GPT entry bounds")
        }
        let byteCount = count * esize
        guard byteCount <= 16 * 1024 * 1024,
              lba <= UInt64(Int64.max / Int64(sector)) else {
            throw MirageError.io("\(name) has invalid GPT table bounds")
        }
        let raw = try readExactly(byteCount, at: lba * UInt64(sector))
        var parts: [GPTPartition] = []
        for i in 0..<count {
            let e = raw.subdata(in: (i * esize)..<((i + 1) * esize))
            guard e.count >= 128 else { break }
            let first = e.u64(32), last = e.u64(40)
            guard first != 0 else { continue }
            let nameData = e.subdata(in: 56..<128)
            let name = String(data: nameData, encoding: .utf16LittleEndian)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? "?"
            guard first <= last,
                  first <= UInt64(Int.max / sector),
                  last - first + 1 <= UInt64(Int.max / sector) else {
                throw MirageError.io("\(name) has an invalid GPT partition range")
            }
            parts.append(.init(name: name, offset: Int(first) * sector, size: Int(last - first + 1) * sector, source: nil))
        }
        return parts
    }

    static func gptEntry(name: String, first: Int, last: Int) -> Data {
        var e = Data()
        e.append(guidLE(basicData))
        e.append(guidLE(uuid5(namespace, name)))
        e.append(le64(UInt64(first)))
        e.append(le64(UInt64(last)))
        e.append(le64(0))
        var n = Data(name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        n.append(Data(count: 72 - n.count))
        e.append(n)
        return e
    }

    static func gptHeader(my: Int, alt: Int, first: Int, last: Int, entries: Int, crc: UInt32, disk: Foundation.UUID) -> Data {
        var h = Data("EFI PART".utf8)
        h.append(le32(0x0001_0000))
        h.append(le32(92))
        h.append(le32(0))
        h.append(le32(0))
        h.append(le64(UInt64(my)))
        h.append(le64(UInt64(alt)))
        h.append(le64(UInt64(first)))
        h.append(le64(UInt64(last)))
        h.append(guidLE(disk))
        h.append(le64(UInt64(entries)))
        h.append(le32(128))
        h.append(le32(128))
        h.append(le32(crc))
        let hcrc = crc32(h)
        h.replaceSubrange(16..<20, with: le32(hcrc))
        h.append(Data(count: sector - h.count))
        return h
    }

    /// RFC 4122 name-based UUID (SHA-1), as Python's uuid.uuid5.
    static func uuid5(_ ns: Foundation.UUID, _ name: String) -> Foundation.UUID {
        var input = Data(withUnsafeBytes(of: ns.uuid) { Array($0) })
        input.append(Data(name.utf8))
        var b = Array(Insecure.SHA1.hash(data: input).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return Foundation.UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                                      b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Mixed-endian GUID bytes (Python's UUID.bytes_le).
    static func guidLE(_ u: Foundation.UUID) -> Data {
        let b = withUnsafeBytes(of: u.uuid) { Array($0) }
        return Data([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...])
    }

    static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    static func replace(_ url: URL, with tmp: URL) throws {
        #if os(Windows)
        try MirageFileIO.replaceFile(tmp, destination: url, allowOverwrite: true)
        #else
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
        #endif
    }
}

protocol ImageWriter: AnyObject {
    func seek(toOffset offset: UInt64) throws
    func write<T: DataProtocol>(contentsOf data: T) throws
}

extension FileHandle: ImageWriter {}

/// Sequential writer backed directly by `MirageFileIO.writeAll` so borrowed
/// CRT file descriptors on Windows are never closed by `FileHandle.deinit`.
final class ManagedDescriptorWriter: ImageWriter {
    let descriptor: Int32
    var offset: Int64 = 0

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func seek(toOffset offset: UInt64) throws {
        guard offset <= UInt64(Int64.max) else {
            throw MirageError.io("Invalid managed image seek offset")
        }
        self.offset = Int64(offset)
    }

    func write<T: DataProtocol>(contentsOf data: T) throws {
        let bytes = data as? Data ?? Data(data)
        guard !bytes.isEmpty else { return }
        try MirageFileIO.writeAll(descriptor, data: bytes, offset: offset)
        offset += Int64(bytes.count)
    }
}

enum MirageFileIO {
    static func truncate(_ descriptor: Int32, size: Int64, sparse: Bool = false) throws {
        guard size >= 0 else { throw MirageError.invalid("File size cannot be negative") }
        #if os(Windows)
        let handle = try winHandle(for: descriptor)
        if sparse {
            var returned: DWORD = 0
            _ = DeviceIoControl(handle, DWORD(0x0009_00C4), nil, 0, nil, 0, &returned, nil)
        }
        var target = LARGE_INTEGER()
        target.QuadPart = size
        guard SetFilePointerEx(handle, target, nil, DWORD(FILE_BEGIN)),
              SetEndOfFile(handle) else {
            throw MirageError.io("Cannot size managed image (Win32 error \(GetLastError()))")
        }
        var zero = LARGE_INTEGER()
        zero.QuadPart = 0
        _ = SetFilePointerEx(handle, zero, nil, DWORD(FILE_BEGIN))
        #else
        guard ftruncate(descriptor, off_t(size)) == 0 else {
            throw MirageError.io("Cannot size managed image: \(String(cString: strerror(errno)))")
        }
        #endif
    }

    static func readAll(_ descriptor: Int32, offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw MirageError.io("Invalid image read range") }
        if count == 0 { return Data() }
        #if os(Windows)
        let handle = try winHandle(for: descriptor)
        var saved = LARGE_INTEGER()
        var zero = LARGE_INTEGER()
        zero.QuadPart = 0
        let hasSaved = SetFilePointerEx(handle, zero, &saved, DWORD(FILE_CURRENT))
        defer { if hasSaved { _ = SetFilePointerEx(handle, saved, nil, DWORD(FILE_BEGIN)) } }
        var target = LARGE_INTEGER()
        target.QuadPart = offset
        guard SetFilePointerEx(handle, target, nil, DWORD(FILE_BEGIN)) else {
            throw MirageError.io("Cannot seek managed image (Win32 error \(GetLastError()))")
        }
        var data = Data(count: count)
        let readCount = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            var completed = 0
            while completed < count {
                let toRead = DWORD(min(count - completed, 1 << 24))
                var got: DWORD = 0
                guard ReadFile(handle, base.advanced(by: completed), toRead, &got, nil),
                      got > 0 else { return -1 }
                completed += Int(got)
            }
            return completed
        }
        guard readCount == count else {
            throw MirageError.io("Cannot read managed image descriptor")
        }
        return data
        #else
        var data = Data(count: count)
        let readCount = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            var completed = 0
            while completed < count {
                let n = pread(descriptor, base.advanced(by: completed), count - completed,
                              off_t(offset + Int64(completed)))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return -1 }
                completed += n
            }
            return completed
        }
        guard readCount == count else {
            throw MirageError.io("Cannot read managed image descriptor")
        }
        return data
        #endif
    }

    static func writeAll(_ descriptor: Int32, data: Data, offset: Int64) throws {
        guard offset >= 0 else { throw MirageError.io("Invalid image write offset") }
        if data.isEmpty { return }
        #if os(Windows)
        let handle = try winHandle(for: descriptor)
        var saved = LARGE_INTEGER()
        var zero = LARGE_INTEGER()
        zero.QuadPart = 0
        let hasSaved = SetFilePointerEx(handle, zero, &saved, DWORD(FILE_CURRENT))
        defer { if hasSaved { _ = SetFilePointerEx(handle, saved, nil, DWORD(FILE_BEGIN)) } }
        var target = LARGE_INTEGER()
        target.QuadPart = offset
        guard SetFilePointerEx(handle, target, nil, DWORD(FILE_BEGIN)) else {
            throw MirageError.io("Cannot seek managed image (Win32 error \(GetLastError()))")
        }
        let complete = data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var written = 0
            while written < buffer.count {
                let toWrite = DWORD(min(buffer.count - written, 1 << 24))
                var put: DWORD = 0
                guard WriteFile(handle, base.advanced(by: written), toWrite, &put, nil),
                      put > 0 else { return false }
                written += Int(put)
            }
            return true
        }
        guard complete else {
            throw MirageError.io("Cannot write managed image descriptor (Win32 error \(GetLastError()))")
        }
        #else
        let complete = data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var written = 0
            while written < buffer.count {
                let count = pwrite(descriptor, base.advanced(by: written), buffer.count - written,
                                   off_t(offset + Int64(written)))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                written += count
            }
            return true
        }
        guard complete else {
            throw MirageError.io("Cannot write managed image descriptor: \(String(cString: strerror(errno)))")
        }
        #endif
    }

    #if os(Windows)
    static func winHandle(for descriptor: Int32) throws -> HANDLE {
        let raw = _get_osfhandle(descriptor)
        guard raw != -1, let handle = HANDLE(bitPattern: raw), handle != INVALID_HANDLE_VALUE else {
            throw MirageError.io("Invalid managed image file descriptor")
        }
        return handle
    }

    static func openReadOnly(_ url: URL) throws -> Int32? {
        let native = windowsFilePath(url)
        let opened = native.withCString(encodedAs: UTF16.self) { wpath in
            CreateFileW(wpath,
                        DWORD(GENERIC_READ),
                        DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                        nil,
                        DWORD(OPEN_EXISTING),
                        DWORD(FILE_ATTRIBUTE_NORMAL),
                        nil)
        }
        guard let handle = opened, handle != INVALID_HANDLE_VALUE else {
            let err = GetLastError()
            if err == DWORD(ERROR_FILE_NOT_FOUND) || err == DWORD(ERROR_PATH_NOT_FOUND) {
                return nil
            }
            throw MirageError.io("Cannot open managed image \(url.lastPathComponent) (Win32 error \(err))")
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info),
              (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY)) == 0 else {
            CloseHandle(handle)
            throw MirageError.io("Managed image path is not a regular file")
        }
        let fd = _open_osfhandle(Int(bitPattern: handle), Int32(_O_RDONLY | _O_BINARY))
        guard fd >= 0 else {
            CloseHandle(handle)
            throw MirageError.io("Cannot convert managed image handle to file descriptor")
        }
        return fd
    }

    static func openReadWrite(_ url: URL, createNew: Bool) throws -> Int32 {
        let native = windowsFilePath(url)
        let disposition: DWORD = createNew ? DWORD(CREATE_NEW) : DWORD(OPEN_EXISTING)
        let opened = native.withCString(encodedAs: UTF16.self) { wpath in
            CreateFileW(wpath,
                        DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                        DWORD(FILE_SHARE_READ),
                        nil,
                        disposition,
                        DWORD(FILE_ATTRIBUTE_NORMAL),
                        nil)
        }
        guard let handle = opened, handle != INVALID_HANDLE_VALUE else {
            throw MirageError.io("Cannot open staged image \(url.lastPathComponent) (Win32 error \(GetLastError()))")
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info),
              (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY)) == 0 else {
            CloseHandle(handle)
            throw MirageError.io("Staged image path is not a regular file")
        }
        let fd = _open_osfhandle(Int(bitPattern: handle), Int32(_O_RDWR | _O_BINARY))
        guard fd >= 0 else {
            CloseHandle(handle)
            throw MirageError.io("Cannot convert staged image handle to file descriptor")
        }
        return fd
    }

    static func size(of descriptor: Int32) throws -> Int64 {
        let handle = try winHandle(for: descriptor)
        var li = LARGE_INTEGER()
        guard GetFileSizeEx(handle, &li), li.QuadPart >= 0 else {
            throw MirageError.io("Cannot read managed image size (Win32 error \(GetLastError()))")
        }
        return li.QuadPart
    }

    static func sync(_ descriptor: Int32) throws {
        let handle = try winHandle(for: descriptor)
        guard FlushFileBuffers(handle) else {
            throw MirageError.io("Cannot flush managed image (Win32 error \(GetLastError()))")
        }
    }

    static func close(_ descriptor: Int32) {
        _ = _close(descriptor)
    }

    static func duplicate(_ descriptor: Int32) throws -> Int32 {
        let dup = _dup(descriptor)
        guard dup >= 0 else {
            throw MirageError.io("Cannot duplicate managed image descriptor")
        }
        return dup
    }

    static func replaceFile(_ source: URL, destination: URL, allowOverwrite: Bool) throws {
        let srcPath = windowsFilePath(source)
        let dstPath = windowsFilePath(destination)
        let flags: DWORD = allowOverwrite
            ? DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)
            : DWORD(MOVEFILE_WRITE_THROUGH)
        var lastError: DWORD = 0
        for attempt in 0..<8 {
            let moved = srcPath.withCString(encodedAs: UTF16.self) { wsrc in
                dstPath.withCString(encodedAs: UTF16.self) { wdst in
                    MoveFileExW(wsrc, wdst, flags)
                }
            }
            if moved { return }
            lastError = GetLastError()
            if (lastError == DWORD(ERROR_SHARING_VIOLATION) || lastError == DWORD(ERROR_ACCESS_DENIED)) && attempt < 7 {
                Sleep(DWORD(20 * (attempt + 1)))
                continue
            }
            break
        }
        throw MirageError.io("Cannot publish \(destination.lastPathComponent) (Win32 error \(lastError))")
    }

    static func copyFileExclusive(_ source: URL, destination: URL) throws {
        let srcPath = windowsFilePath(source)
        let dstPath = windowsFilePath(destination)
        let copied = srcPath.withCString(encodedAs: UTF16.self) { wsrc in
            dstPath.withCString(encodedAs: UTF16.self) { wdst in
                CopyFileW(wsrc, wdst, true)
            }
        }
        guard copied else {
            throw MirageError.io("Cannot stage copy of \(source.lastPathComponent) (Win32 error \(GetLastError()))")
        }
    }
    #endif
}

#if canImport(Darwin)
/// Descriptor-bound access to one device's managed backing image. The device
/// and profile locks are part of every operation's authority.
enum ManagedImageTransaction {
    static func withRead<T>(library: MirageLibrary, device: VirtualDevice,
                            role: DeviceStorage.ImageFile.Role,
                            whileHoldingDevice deviceLock: DeviceLaunchLock,
                            whileHoldingProfile profileLock: ProfileLaunchLock,
                            body: (Int32, Int64) throws -> T) throws -> T {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock)
        let directory = try openDeviceDirectory(library: library, deviceID: device.id)
        defer { Darwin.close(directory.descriptor) }
        let name = imageName(role)
        let descriptor = name.withCString {
            Darwin.openat(directory.descriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw imagePathError("open", role: role) }
        defer { Darwin.close(descriptor) }
        let info = try validateImage(descriptor, directory: directory.descriptor,
                                    name: name, role: role)
        try validateDirectory(directory)
        return try body(descriptor, Int64(info.st_size))
    }

    static func create(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role, expectedSize: Int64,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        guard expectedSize > 0 else { throw MirageError.invalid("Managed image size must be positive") }
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock, role: role)
        let directory = try openDeviceDirectory(library: library, deviceID: device.id)
        defer { Darwin.close(directory.descriptor) }
        let finalName = imageName(role)
        try requireMissing(finalName, in: directory.descriptor, role: role)

        let stageName = ".\(finalName).stage-\(UUID().uuidString.lowercased())"
        let stageFD = stageName.withCString {
            Darwin.openat(directory.descriptor, $0,
                          O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard stageFD >= 0 else { throw MirageError.io("Cannot create a staged \(role.title) image") }
        var published = false
        defer {
            if !published { removeOwnedStage(stageFD, name: stageName, directory: directory.descriptor) }
            Darwin.close(stageFD)
        }

        _ = try validateImage(stageFD, directory: directory.descriptor,
                              name: stageName, role: role)
        try body(stageFD)
        let staged = try validateImage(stageFD, directory: directory.descriptor,
                                       name: stageName, role: role)
        guard staged.st_size == expectedSize else {
            throw MirageError.invalid("Staged \(role.title) image has an unexpected size")
        }
        guard fsync(stageFD) == 0 else { throw imagePathError("synchronize", role: role) }
        try validateDirectory(directory)
        try requireMissing(finalName, in: directory.descriptor, role: role)
        try requireIdentity(staged, name: stageName, directory: directory.descriptor,
                            message: "Staged \(role.title) image path changed before publish")
        guard renameatx_np(directory.descriptor, stageName, directory.descriptor,
                           finalName, UInt32(RENAME_EXCL)) == 0 else {
            throw MirageError.io("Cannot publish new \(role.title) image without replacing an existing path")
        }
        published = true
        _ = try validateImage(stageFD, directory: directory.descriptor,
                              name: finalName, role: role)
        guard fsync(directory.descriptor) == 0 else {
            throw MirageError.io("Cannot synchronize the device directory after publishing \(role.title)")
        }
    }

    static func update(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        try updateResult(library: library, device: device, role: role,
                         whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock,
                         body: body)
    }

    @discardableResult
    static func updateResult<T>(library: MirageLibrary, device: VirtualDevice,
                                role: DeviceStorage.ImageFile.Role,
                                whileHoldingDevice deviceLock: DeviceLaunchLock,
                                whileHoldingProfile profileLock: ProfileLaunchLock,
                                expectedSize: Int64? = nil,
                                publishWhen: (T) -> Bool = { _ in true },
                                body: (Int32) throws -> T) throws -> T {
        let update = try StagedUpdate.open(library: library, device: device, role: role,
                                           deviceLock: deviceLock, profileLock: profileLock)
        defer { update.close() }
        let result = try body(update.descriptor)
        if publishWhen(result) { try update.publish(expectedSize: expectedSize) }
        return result
    }

    @discardableResult
    static func updateResultAsync<T>(library: MirageLibrary, device: VirtualDevice,
                                     role: DeviceStorage.ImageFile.Role,
                                     whileHoldingDevice deviceLock: DeviceLaunchLock,
                                     whileHoldingProfile profileLock: ProfileLaunchLock,
                                     expectedSize: Int64? = nil,
                                     publishWhen: (T) -> Bool = { _ in true },
                                     body: (Int32) async throws -> T) async throws -> T {
        let update = try StagedUpdate.open(library: library, device: device, role: role,
                                           deviceLock: deviceLock, profileLock: profileLock)
        defer { update.close() }
        let result = try await body(update.descriptor)
        if publishWhen(result) { try update.publish(expectedSize: expectedSize) }
        return result
    }

    private final class StagedUpdate {
        let directory: OpenDirectory
        let role: DeviceStorage.ImageFile.Role
        let finalName: String
        let stageName: String
        let originalDescriptor: Int32
        let descriptor: Int32
        let originalInfo: stat
        private var published = false
        private var closed = false

        private init(directory: OpenDirectory, role: DeviceStorage.ImageFile.Role,
                     finalName: String, stageName: String, originalDescriptor: Int32,
                     descriptor: Int32, originalInfo: stat) {
            self.directory = directory
            self.role = role
            self.finalName = finalName
            self.stageName = stageName
            self.originalDescriptor = originalDescriptor
            self.descriptor = descriptor
            self.originalInfo = originalInfo
        }

        static func open(library: MirageLibrary, device: VirtualDevice,
                         role: DeviceStorage.ImageFile.Role,
                         deviceLock: DeviceLaunchLock,
                         profileLock: ProfileLaunchLock) throws -> StagedUpdate {
            try validateAuthority(library: library, device: device,
                                  deviceLock: deviceLock, profileLock: profileLock, role: role)
            let directory = try openDeviceDirectory(library: library, deviceID: device.id)
            var originalDescriptor: Int32 = -1
            var stageDescriptor: Int32 = -1
            var createdStageName: String?
            var cloneCreated = false
            var cloneInfo = stat()
            var cloneInfoVerified = false
            do {
                let finalName = imageName(role)
                originalDescriptor = finalName.withCString {
                    Darwin.openat(directory.descriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard originalDescriptor >= 0 else { throw imagePathError("open", role: role) }
                let originalInfo = try validateImage(originalDescriptor, directory: directory.descriptor,
                                                      name: finalName, role: role)
                let stageName = ".\(finalName).stage-\(UUID().uuidString.lowercased())"
                createdStageName = stageName
                guard fclonefileat(originalDescriptor, directory.descriptor, stageName, 0) == 0 else {
                    throw MirageError.io("Cannot safely stage \(role.title) image for update: \(String(cString: strerror(errno)))")
                }
                cloneCreated = true
                guard stageName.withCString({ fstatat(directory.descriptor, $0, &cloneInfo, AT_SYMLINK_NOFOLLOW) }) == 0,
                      (cloneInfo.st_mode & S_IFMT) == S_IFREG,
                      cloneInfo.st_uid == geteuid(), cloneInfo.st_dev == originalInfo.st_dev else {
                    throw MirageError.io("Staged \(role.title) image path is not a verified clone")
                }
                cloneInfoVerified = true
                stageDescriptor = stageName.withCString {
                    Darwin.openat(directory.descriptor, $0, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                }
                guard stageDescriptor >= 0 else { throw imagePathError("open stage", role: role) }
                let stagedInfo = try validateImage(stageDescriptor, directory: directory.descriptor,
                                                   name: stageName, role: role)
                guard stagedInfo.st_size == originalInfo.st_size else {
                    throw MirageError.io("Staged \(role.title) image does not match its source size")
                }
                return StagedUpdate(directory: directory, role: role, finalName: finalName,
                                    stageName: stageName, originalDescriptor: originalDescriptor,
                                    descriptor: stageDescriptor, originalInfo: originalInfo)
            } catch {
                if stageDescriptor >= 0 {
                    if let createdStageName {
                        removeOwnedStage(stageDescriptor, name: createdStageName,
                                         directory: directory.descriptor)
                    }
                    Darwin.close(stageDescriptor)
                } else if cloneCreated, cloneInfoVerified, let createdStageName {
                    removeOwnedStage(cloneInfo, name: createdStageName,
                                     directory: directory.descriptor)
                }
                if originalDescriptor >= 0 { Darwin.close(originalDescriptor) }
                Darwin.close(directory.descriptor)
                throw error
            }
        }

        func publish(expectedSize: Int64?) throws {
            let verifiedStage = try validateImage(descriptor, directory: directory.descriptor,
                                                  name: stageName, role: role)
            let requiredSize = expectedSize ?? Int64(originalInfo.st_size)
            guard requiredSize >= 0, verifiedStage.st_size == requiredSize else {
                throw MirageError.io("Staged \(role.title) image has an unexpected size")
            }
            guard fsync(descriptor) == 0 else { throw imagePathError("synchronize", role: role) }
            try validateDirectory(directory)
            try requireIdentity(originalInfo, name: finalName, directory: directory.descriptor,
                                message: "Managed \(role.title) image path changed before publish")
            try requireIdentity(verifiedStage, name: stageName, directory: directory.descriptor,
                                message: "Staged \(role.title) image path changed before publish")

            guard renameatx_np(directory.descriptor, stageName, directory.descriptor,
                               finalName, UInt32(RENAME_SWAP)) == 0 else {
                throw MirageError.io("Cannot atomically publish staged \(role.title) image")
            }
            var publishedInfo = stat()
            var displacedInfo = stat()
            let publishedMatches = finalName.withCString {
                fstatat(directory.descriptor, $0, &publishedInfo, AT_SYMLINK_NOFOLLOW) == 0 &&
                    sameFile(publishedInfo, verifiedStage)
            }
            let displacedMatches = stageName.withCString {
                fstatat(directory.descriptor, $0, &displacedInfo, AT_SYMLINK_NOFOLLOW) == 0 &&
                    sameFile(displacedInfo, originalInfo)
            }
            guard publishedMatches, displacedMatches else {
                throw MirageError.io("Managed \(role.title) image path changed during atomic publish; refusing further changes")
            }
            published = true
            guard stageName.withCString({ unlinkat(directory.descriptor, $0, 0) }) == 0 else {
                throw MirageError.io("Published \(role.title) image but could not remove its verified original stage")
            }
            guard fsync(directory.descriptor) == 0 else {
                throw MirageError.io("Published \(role.title) image but could not synchronize its directory")
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            if !published {
                removeOwnedStage(descriptor, name: stageName, directory: directory.descriptor)
            }
            Darwin.close(descriptor)
            Darwin.close(originalDescriptor)
            Darwin.close(directory.descriptor)
        }

        deinit { close() }
    }

    static func writeAll(_ descriptor: Int32, data: Data, offset: off_t) throws {
        try MirageFileIO.writeAll(descriptor, data: data, offset: Int64(offset))
    }

    private struct OpenDirectory {
        let descriptor: Int32
        let path: String
        let device: dev_t
        let inode: ino_t
    }

    private static func validateAuthority(library: MirageLibrary, device: VirtualDevice,
                                          deviceLock: DeviceLaunchLock,
                                          profileLock: ProfileLaunchLock,
                                          role: DeviceStorage.ImageFile.Role? = nil) throws {
        try deviceLock.assertHeld(library: library, deviceID: device.id)
        try profileLock.assertHeld(library: library, profileID: device.profileID)
        guard let profile = library.profile(device.profileID) else {
            throw MirageError.notFound("Device profile \(device.profileID) does not exist")
        }
        if let role {
            let enabled: Bool
            switch role {
            case .mainNOR: enabled = profile.storage.mainNOR
            case .sensorNOR: enabled = profile.storage.sensorNORSize != nil
            case .nand: enabled = profile.storage.nand != nil
            case .emmc: enabled = profile.storage.emmc != nil
            }
            guard enabled else {
                throw MirageError.invalid("\(role.title) is not enabled by the device profile")
            }
        }
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: deviceLock)
    }

    static func validateDeviceDirectory(library: MirageLibrary, device: VirtualDevice,
                                         whileHoldingDevice deviceLock: DeviceLaunchLock,
                                         whileHoldingProfile profileLock: ProfileLaunchLock) throws {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock)
        let directory = try openDeviceDirectory(library: library, deviceID: device.id)
        defer { Darwin.close(directory.descriptor) }
        try validateDirectory(directory)
    }

    static func exists(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock) throws -> Bool {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock, role: role)
        let directory = try openDeviceDirectory(library: library, deviceID: device.id)
        defer { Darwin.close(directory.descriptor) }
        let name = imageName(role)
        var info = stat()
        if name.withCString({ fstatat(directory.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else {
                throw MirageError.io("Managed \(role.title) path is not a user-owned regular file")
            }
            return true
        }
        guard errno == ENOENT else { throw imagePathError("inspect", role: role) }
        return false
    }

    static func size(of descriptor: Int32) throws -> Int64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else {
            throw MirageError.io("Managed image descriptor is not a regular file")
        }
        return Int64(info.st_size)
    }

    static func copy(from source: Int32, size: Int64, to destination: Int32) throws {
        guard size >= 0 else { throw MirageError.invalid("Managed image size is invalid") }
        var offset: Int64 = 0
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        while offset < size {
            let wanted = Int(min(Int64(bytes.count), size - offset))
            let count = bytes.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                var completed = 0
                while completed < wanted {
                    let result = pread(source, base.advanced(by: completed), wanted - completed,
                                       off_t(offset + Int64(completed)))
                    if result < 0 && errno == EINTR { continue }
                    guard result > 0 else { return -1 }
                    completed += result
                }
                return completed
            }
            guard count == wanted else { throw MirageError.io("Cannot read complete managed image descriptor") }
            try ImageBuilder.writeAll(to: destination, data: Data(bytes.prefix(count)), offset: offset)
            offset += Int64(count)
        }
    }

    private static func imageName(_ role: DeviceStorage.ImageFile.Role) -> String {
        switch role {
        case .mainNOR: return "nor.img"
        case .sensorNOR: return "sensor-nor.img"
        case .nand: return "nand.img"
        case .emmc: return "emmc.img"
        }
    }

    private static func openDeviceDirectory(library: MirageLibrary, deviceID: UUID) throws -> OpenDirectory {
        let deviceURL = library.deviceDirectory(deviceID).standardizedFileURL
        let logicalPath = deviceURL.path
        let path = try library.canonicalFilePath(for: deviceURL)
        guard logicalPath.hasPrefix("/"), path.hasPrefix("/") else {
            throw MirageError.invalid("Managed device path must be absolute")
        }
        var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw MirageError.io("Cannot open filesystem root for managed image access") }
        for component in path.split(separator: "/").map(String.init) {
            guard component != ".", component != ".." else {
                Darwin.close(current)
                throw MirageError.invalid("Managed device directory contains an unsafe path component")
            }
            let next = component.withCString {
                Darwin.openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else {
                let error = MirageError.io("Cannot safely open managed device directory component \(component): \(String(cString: strerror(errno)))")
                Darwin.close(current)
                throw error
            }
            Darwin.close(current)
            current = next
        }
        var opened = stat()
        var named = stat()
        guard fstat(current, &opened) == 0,
              lstat(logicalPath, &named) == 0,
              sameFile(opened, named),
              (opened.st_mode & S_IFMT) == S_IFDIR,
              opened.st_uid == geteuid(), opened.st_mode & mode_t(0o022) == 0 else {
            Darwin.close(current)
            throw MirageError.io("Managed device directory is not a stable private directory")
        }
        return OpenDirectory(descriptor: current, path: logicalPath,
                             device: opened.st_dev, inode: opened.st_ino)
    }

    private static func validateDirectory(_ directory: OpenDirectory) throws {
        var opened = stat()
        var named = stat()
        guard fstat(directory.descriptor, &opened) == 0,
              lstat(directory.path, &named) == 0,
              sameFile(opened, named),
              opened.st_dev == directory.device, opened.st_ino == directory.inode,
              (opened.st_mode & S_IFMT) == S_IFDIR else {
            throw MirageError.io("Managed device directory changed during image operation")
        }
    }

    private static func validateImage(_ descriptor: Int32, directory: Int32,
                                      name: String, role: DeviceStorage.ImageFile.Role) throws -> stat {
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0,
              name.withCString({ fstatat(directory, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              sameFile(opened, named),
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_uid == geteuid(), opened.st_size >= 0 else {
            throw MirageError.io("\(role.title) path changed or is not a user-owned regular file")
        }
        return opened
    }

    private static func requireMissing(_ name: String, in directory: Int32,
                                       role: DeviceStorage.ImageFile.Role) throws {
        var info = stat()
        if name.withCString({ fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 {
            throw MirageError.invalid("Refusing to replace existing \(role.title) image")
        }
        guard errno == ENOENT else { throw imagePathError("inspect destination", role: role) }
    }

    private static func requireIdentity(_ expected: stat, name: String, directory: Int32,
                                        message: String) throws {
        var named = stat()
        guard name.withCString({ fstatat(directory, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              sameFile(expected, named) else { throw MirageError.io(message) }
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func removeOwnedStage(_ descriptor: Int32, name: String, directory: Int32) {
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0,
              name.withCString({ fstatat(directory, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              sameFile(opened, named) else { return }
        _ = name.withCString { unlinkat(directory, $0, 0) }
    }

    private static func removeOwnedStage(_ expected: stat, name: String, directory: Int32) {
        var named = stat()
        guard name.withCString({ fstatat(directory, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              sameFile(expected, named) else { return }
        _ = name.withCString { unlinkat(directory, $0, 0) }
    }

    private static func imagePathError(_ operation: String,
                                       role: DeviceStorage.ImageFile.Role) -> MirageError {
        MirageError.io("Cannot \(operation) managed \(role.title) image: \(String(cString: strerror(errno)) )")
    }
}

private enum StandaloneImageAccess {
    struct OpenFile {
        let descriptor: Int32
        let parentDescriptor: Int32
        let name: String
        let path: String

        func close() {
            Darwin.close(descriptor)
            Darwin.close(parentDescriptor)
        }
    }

    static func makeStagingDirectory() throws -> URL {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let staging = parent.appendingPathComponent("mirage-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(staging.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & mode_t(0o077) == 0 else {
            throw MirageError.io("Standalone image staging directory is not private")
        }
        return staging
    }

    static func stageExternalFile(_ source: URL, in staging: URL, name: String,
                                  library: MirageLibrary) throws -> URL {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw MirageError.invalid("Invalid staging filename")
        }
        let destination = staging.appendingPathComponent(name)
        try copyExternalFile(source, to: destination, library: library)
        return destination
    }

    static func stageExternalTree(_ source: URL, in staging: URL, name: String,
                                  library: MirageLibrary) throws -> URL {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
              try !library.isManagedDevicePath(source) else {
            throw MirageError.invalid("Managed device paths cannot be used as standalone image inputs")
        }
        let canonicalPath = try library.canonicalFilePath(for: source)
        let sourceFD = try openDirectory(canonicalPath)
        defer { Darwin.close(sourceFD) }
        var rootInfo = stat()
        guard fstat(sourceFD, &rootInfo) == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw MirageError.invalid("Standalone input tree must be a directory")
        }
        let canonical = URL(fileURLWithPath: canonicalPath, isDirectory: true)
        let destination = staging.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        guard let enumerator = FileManager.default.enumerator(at: canonical,
                                                              includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            throw MirageError.io("Cannot enumerate standalone input tree")
        }
        let prefix = canonical.path.hasSuffix("/") ? canonical.path : canonical.path + "/"
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw MirageError.invalid("Symbolic links are not accepted in standalone image inputs")
            }
            guard item.path.hasPrefix(prefix) else {
                throw MirageError.invalid("Standalone input tree escaped its root")
            }
            let relative = String(item.path.dropFirst(prefix.count))
            guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else {
                throw MirageError.invalid("Invalid relative path in standalone input tree")
            }
            let target = destination.appendingPathComponent(relative)
            if values.isDirectory == true {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } else {
                try copyExternalFile(item, to: target, library: library)
            }
        }
        return destination
    }

    static func copyExternalFile(_ source: URL, to destination: URL,
                                 library: MirageLibrary) throws {
        let input = try openExternalFile(source, library: library)
        defer { input.close() }
        var info = stat()
        guard fstat(input.descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else {
            throw MirageError.invalid("Standalone image input must be a regular file")
        }
        try withExclusiveOutput(at: destination, library: library) { output in
            try copy(input.descriptor, size: info.st_size, to: output)
        }
    }

    static func openExternalFile(_ url: URL, library: MirageLibrary) throws -> OpenFile {
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Managed device paths cannot be used as standalone image inputs")
        }
        let canonical = try library.canonicalFilePath(for: url)
        guard try !library.isManagedDevicePath(URL(fileURLWithPath: canonical)) else {
            throw MirageError.invalid("Managed device paths cannot be used as standalone image inputs")
        }
        let name = (canonical as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else {
            throw MirageError.invalid("Standalone image input must name a file")
        }
        let parent = try openDirectory((canonical as NSString).deletingLastPathComponent)
        let descriptor = name.withCString { Darwin.openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            let error = MirageError.io("Cannot safely open standalone image input: \(String(cString: strerror(errno)))")
            Darwin.close(parent)
            throw error
        }
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0,
              name.withCString({ fstatat(parent, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG,
              try !library.isManagedDevicePath(URL(fileURLWithPath: descriptorPath(descriptor))) else {
            let error = MirageError.invalid("Standalone input changed or resolves inside the managed device tree")
            Darwin.close(descriptor)
            Darwin.close(parent)
            throw error
        }
        return OpenFile(descriptor: descriptor, parentDescriptor: parent, name: name, path: canonical)
    }

    static func withExclusiveOutput(at url: URL, library: MirageLibrary,
                                    body: (Int32) throws -> Void) throws {
        guard try !library.isManagedDevicePath(url) else {
            throw MirageError.invalid("Standalone image outputs cannot be placed inside the managed device tree")
        }
        let canonical = try library.canonicalFilePath(for: url)
        guard try !library.isManagedDevicePath(URL(fileURLWithPath: canonical)) else {
            throw MirageError.invalid("Standalone image outputs cannot be placed inside the managed device tree")
        }
        let name = (canonical as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else {
            throw MirageError.invalid("Standalone image output must name a file")
        }
        let parent = try openDirectory((canonical as NSString).deletingLastPathComponent)
        let descriptor = name.withCString {
            Darwin.openat(parent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else {
            let error = MirageError.io("Cannot exclusively create standalone image output: \(String(cString: strerror(errno)))")
            Darwin.close(parent)
            throw error
        }
        var opened = stat()
        var named = stat()
        do {
            guard fstat(descriptor, &opened) == 0,
                  name.withCString({ fstatat(parent, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
                  opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
                  (opened.st_mode & S_IFMT) == S_IFREG,
                  try !library.isManagedDevicePath(URL(fileURLWithPath: descriptorPath(descriptor))) else {
                throw MirageError.invalid("Standalone output changed or resolves inside the managed device tree")
            }
            try body(descriptor)
            guard fsync(descriptor) == 0 else {
                throw MirageError.io("Cannot synchronize standalone image output: \(String(cString: strerror(errno)))")
            }
            Darwin.close(descriptor)
            Darwin.close(parent)
        } catch {
            var current = stat()
            if name.withCString({ fstatat(parent, $0, &current, AT_SYMLINK_NOFOLLOW) }) == 0,
               current.st_dev == opened.st_dev, current.st_ino == opened.st_ino {
                _ = name.withCString { unlinkat(parent, $0, 0) }
            }
            Darwin.close(descriptor)
            Darwin.close(parent)
            throw error
        }
    }

    static func publish(_ generated: URL, at destination: URL, library: MirageLibrary) throws {
        let input = try openExternalFile(generated, library: library)
        defer { input.close() }
        var info = stat()
        guard fstat(input.descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else {
            throw MirageError.io("Generated standalone image is not a regular file")
        }
        try withExclusiveOutput(at: destination, library: library) { output in
            try copy(input.descriptor, size: info.st_size, to: output)
        }
    }

    static func writeAll(_ descriptor: Int32, data: Data, offset: off_t) throws {
        let result = data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return data.isEmpty }
            var completed = 0
            while completed < buffer.count {
                let count = pwrite(descriptor, base.advanced(by: completed), buffer.count - completed,
                                   offset + off_t(completed))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                completed += count
            }
            return true
        }
        guard result else { throw MirageError.io("Cannot write standalone image: \(String(cString: strerror(errno)))") }
    }

    private static func copy(_ source: Int32, size: off_t, to destination: Int32) throws {
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while offset < size {
            let wanted = Int(min(off_t(buffer.count), size - offset))
            let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let base = bytes.baseAddress else { return -1 }
                while true {
                    let n = pread(source, base, wanted, offset)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            guard count > 0 else { throw MirageError.io("Cannot read standalone image input") }
            let data = Data(buffer.prefix(count))
            try writeAll(destination, data: data, offset: offset)
            offset += off_t(count)
        }
    }

    private static func openDirectory(_ path: String) throws -> Int32 {
        guard path.hasPrefix("/") else { throw MirageError.invalid("Directory path must be absolute") }
        var descriptor = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw MirageError.io("Cannot open filesystem root") }
        for component in path.split(separator: "/").map(String.init) {
            let next = component.withCString {
                Darwin.openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if next < 0 {
                let error = MirageError.io("Cannot safely open standalone image directory component \(component) in \(path): \(String(cString: strerror(errno)))")
                Darwin.close(descriptor)
                throw error
            }
            Darwin.close(descriptor)
            descriptor = next
        }
        return descriptor
    }

    private static func descriptorPath(_ descriptor: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return "/" }
        return String(cString: buffer)
    }
}
#elseif os(Windows) || canImport(Glibc)
enum ManagedImageTransaction {
    static func withRead<T>(library: MirageLibrary, device: VirtualDevice,
                            role: DeviceStorage.ImageFile.Role,
                            whileHoldingDevice deviceLock: DeviceLaunchLock,
                            whileHoldingProfile profileLock: ProfileLaunchLock,
                            body: (Int32, Int64) throws -> T) throws -> T {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock)
        let url = imageURL(library: library, deviceID: device.id, role: role)
        guard let descriptor = try openReadOnly(url) else {
            throw MirageError.notFound("Managed \(role.title) image is missing")
        }
        defer { closeDescriptor(descriptor) }
        let fileSize = try size(of: descriptor)
        return try body(descriptor, fileSize)
    }

    static func create(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role, expectedSize: Int64,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        guard expectedSize > 0 else { throw MirageError.invalid("Managed image size must be positive") }
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock, role: role)
        let dir = library.deviceDirectory(device.id)
        try ensureDeviceDirectory(dir)
        let finalURL = dir.appendingPathComponent(imageName(role))
        guard !FileManager.default.fileExists(atPath: finalURL.path) else {
            throw MirageError.invalid("Managed \(role.title) image already exists")
        }
        let stageURL = dir.appendingPathComponent(".\(imageName(role)).stage-\(Foundation.UUID().uuidString.lowercased())")
        let stageFD = try openReadWrite(stageURL, createNew: true)
        var closed = false
        var published = false
        defer {
            if !closed { closeDescriptor(stageFD) }
            if !published { try? FileManager.default.removeItem(at: stageURL) }
        }
        try body(stageFD)
        let actualSize = try size(of: stageFD)
        guard actualSize == expectedSize else {
            throw MirageError.invalid("Staged \(role.title) image has an unexpected size")
        }
        try syncDescriptor(stageFD)
        closeDescriptor(stageFD)
        closed = true
        try publishFile(stageURL, destination: finalURL, allowOverwrite: false)
        published = true
    }

    static func update(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        try updateResult(library: library, device: device, role: role,
                         whileHoldingDevice: deviceLock, whileHoldingProfile: profileLock,
                         body: body)
    }

    @discardableResult
    static func updateResult<T>(library: MirageLibrary, device: VirtualDevice,
                                role: DeviceStorage.ImageFile.Role,
                                whileHoldingDevice deviceLock: DeviceLaunchLock,
                                whileHoldingProfile profileLock: ProfileLaunchLock,
                                expectedSize: Int64? = nil,
                                publishWhen: (T) -> Bool = { _ in true },
                                body: (Int32) throws -> T) throws -> T {
        let update = try StagedUpdate.open(library: library, device: device, role: role,
                                           deviceLock: deviceLock, profileLock: profileLock)
        defer { update.close() }
        let result = try body(update.descriptor)
        if publishWhen(result) { try update.publish(expectedSize: expectedSize) }
        return result
    }

    @discardableResult
    static func updateResultAsync<T>(library: MirageLibrary, device: VirtualDevice,
                                     role: DeviceStorage.ImageFile.Role,
                                     whileHoldingDevice deviceLock: DeviceLaunchLock,
                                     whileHoldingProfile profileLock: ProfileLaunchLock,
                                     expectedSize: Int64? = nil,
                                     publishWhen: (T) -> Bool = { _ in true },
                                     body: (Int32) async throws -> T) async throws -> T {
        let update = try StagedUpdate.open(library: library, device: device, role: role,
                                           deviceLock: deviceLock, profileLock: profileLock)
        defer { update.close() }
        let result = try await body(update.descriptor)
        if publishWhen(result) { try update.publish(expectedSize: expectedSize) }
        return result
    }

    private final class StagedUpdate {
        let role: DeviceStorage.ImageFile.Role
        let finalURL: URL
        let stageURL: URL
        let originalSize: Int64
        let descriptor: Int32
        private var descriptorClosed = false
        private var published = false

        private init(role: DeviceStorage.ImageFile.Role, finalURL: URL, stageURL: URL,
                     originalSize: Int64, descriptor: Int32) {
            self.role = role
            self.finalURL = finalURL
            self.stageURL = stageURL
            self.originalSize = originalSize
            self.descriptor = descriptor
        }

        static func open(library: MirageLibrary, device: VirtualDevice,
                         role: DeviceStorage.ImageFile.Role,
                         deviceLock: DeviceLaunchLock,
                         profileLock: ProfileLaunchLock) throws -> StagedUpdate {
            try validateAuthority(library: library, device: device,
                                  deviceLock: deviceLock, profileLock: profileLock, role: role)
            let dir = library.deviceDirectory(device.id)
            try ensureDeviceDirectory(dir)
            let finalURL = dir.appendingPathComponent(imageName(role))
            guard let origFD = try openReadOnly(finalURL) else {
                throw MirageError.notFound("Managed \(role.title) image is missing")
            }
            let originalSize = try size(of: origFD)
            closeDescriptor(origFD)

            let stageURL = dir.appendingPathComponent(".\(imageName(role)).stage-\(Foundation.UUID().uuidString.lowercased())")
            try copyExclusive(finalURL, destination: stageURL)
            do {
                let stageFD = try openReadWrite(stageURL, createNew: false)
                return StagedUpdate(role: role, finalURL: finalURL, stageURL: stageURL,
                                    originalSize: originalSize, descriptor: stageFD)
            } catch {
                try? FileManager.default.removeItem(at: stageURL)
                throw error
            }
        }

        func publish(expectedSize: Int64?) throws {
            let actualSize = try size(of: descriptor)
            let requiredSize = expectedSize ?? originalSize
            guard requiredSize >= 0, actualSize == requiredSize else {
                throw MirageError.io("Staged \(role.title) image has an unexpected size")
            }
            try syncDescriptor(descriptor)
            if !descriptorClosed {
                closeDescriptor(descriptor)
                descriptorClosed = true
            }
            try publishFile(stageURL, destination: finalURL, allowOverwrite: true)
            published = true
        }

        func close() {
            if !descriptorClosed {
                closeDescriptor(descriptor)
                descriptorClosed = true
            }
            if !published {
                try? FileManager.default.removeItem(at: stageURL)
            }
        }

        deinit { close() }
    }

    static func validateDeviceDirectory(library: MirageLibrary, device: VirtualDevice,
                                         whileHoldingDevice deviceLock: DeviceLaunchLock,
                                         whileHoldingProfile profileLock: ProfileLaunchLock) throws {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock)
        try ensureDeviceDirectory(library.deviceDirectory(device.id))
    }

    static func exists(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock) throws -> Bool {
        try validateAuthority(library: library, device: device,
                              deviceLock: deviceLock, profileLock: profileLock, role: role)
        let url = imageURL(library: library, deviceID: device.id, role: role)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        guard !isDir.boolValue else {
            throw MirageError.io("Managed \(role.title) path is a directory, not a regular file")
        }
        return true
    }

    static func size(of descriptor: Int32) throws -> Int64 {
        #if os(Windows)
        return try MirageFileIO.size(of: descriptor)
        #else
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else {
            throw MirageError.io("Managed image descriptor is not a regular file")
        }
        return Int64(info.st_size)
        #endif
    }

    static func writeAll(_ descriptor: Int32, data: Data, offset: Int64) throws {
        try MirageFileIO.writeAll(descriptor, data: data, offset: offset)
    }

    static func copy(from source: Int32, size: Int64, to destination: Int32) throws {
        guard size >= 0 else { throw MirageError.invalid("Managed image size is invalid") }
        var offset: Int64 = 0
        while offset < size {
            let wanted = Int(min(Int64(1 << 20), size - offset))
            let chunk = try MirageFileIO.readAll(source, offset: offset, count: wanted)
            try MirageFileIO.writeAll(destination, data: chunk, offset: offset)
            offset += Int64(chunk.count)
        }
    }

    private static func openReadOnly(_ url: URL) throws -> Int32? {
        #if os(Windows)
        return try MirageFileIO.openReadOnly(url)
        #else
        let fd = Glibc.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw MirageError.io("Cannot open managed image \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Glibc.close(fd)
            throw MirageError.io("Managed image path is not a regular file")
        }
        return fd
        #endif
    }

    private static func openReadWrite(_ url: URL, createNew: Bool) throws -> Int32 {
        #if os(Windows)
        return try MirageFileIO.openReadWrite(url, createNew: createNew)
        #else
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | (createNew ? (O_CREAT | O_EXCL) : 0)
        let fd = createNew ? Glibc.open(url.path, flags, mode_t(0o600)) : Glibc.open(url.path, flags)
        guard fd >= 0 else {
            throw MirageError.io("Cannot open staged image \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Glibc.close(fd)
            throw MirageError.io("Staged image path is not a regular file")
        }
        return fd
        #endif
    }

    private static func syncDescriptor(_ descriptor: Int32) throws {
        #if os(Windows)
        try MirageFileIO.sync(descriptor)
        #else
        guard fsync(descriptor) == 0 else {
            throw MirageError.io("Cannot synchronize staged image: \(String(cString: strerror(errno)))")
        }
        #endif
    }

    private static func closeDescriptor(_ descriptor: Int32) {
        #if os(Windows)
        MirageFileIO.close(descriptor)
        #else
        _ = Glibc.close(descriptor)
        #endif
    }

    private static func publishFile(_ source: URL, destination: URL, allowOverwrite: Bool) throws {
        #if os(Windows)
        try MirageFileIO.replaceFile(source, destination: destination, allowOverwrite: allowOverwrite)
        #else
        if !allowOverwrite, FileManager.default.fileExists(atPath: destination.path) {
            throw MirageError.io("Managed image already exists at \(destination.lastPathComponent)")
        }
        guard rename(source.path, destination.path) == 0 else {
            throw MirageError.io("Cannot publish \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        #endif
    }

    private static func copyExclusive(_ source: URL, destination: URL) throws {
        #if os(Windows)
        try MirageFileIO.copyFileExclusive(source, destination: destination)
        #else
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw MirageError.io("Staged path already exists: \(destination.lastPathComponent)")
        }
        try FileManager.default.copyItem(at: source, to: destination)
        #endif
    }

    private static func validateAuthority(library: MirageLibrary, device: VirtualDevice,
                                          deviceLock: DeviceLaunchLock,
                                          profileLock: ProfileLaunchLock,
                                          role: DeviceStorage.ImageFile.Role? = nil) throws {
        try deviceLock.assertHeld(library: library, deviceID: device.id)
        try profileLock.assertHeld(library: library, profileID: device.profileID)
        guard let profile = library.profile(device.profileID) else {
            throw MirageError.notFound("Device profile \(device.profileID) does not exist")
        }
        if let role {
            let enabled: Bool
            switch role {
            case .mainNOR: enabled = profile.storage.mainNOR
            case .sensorNOR: enabled = profile.storage.sensorNORSize != nil
            case .nand: enabled = profile.storage.nand != nil
            case .emmc: enabled = profile.storage.emmc != nil
            }
            guard enabled else {
                throw MirageError.invalid("\(role.title) is not enabled by the device profile")
            }
        }
        try RuntimeOwnerGate.requireInactive(library: library, device: device,
                                             whileHolding: deviceLock)
    }

    private static func ensureDeviceDirectory(_ dir: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw MirageError.io("Managed device path is not a directory")
            }
            return
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private static func imageURL(library: MirageLibrary, deviceID: Foundation.UUID,
                                 role: DeviceStorage.ImageFile.Role) -> URL {
        library.deviceDirectory(deviceID).appendingPathComponent(imageName(role))
    }

    private static func imageName(_ role: DeviceStorage.ImageFile.Role) -> String {
        switch role {
        case .mainNOR: return "nor.img"
        case .sensorNOR: return "sensor-nor.img"
        case .nand: return "nand.img"
        case .emmc: return "emmc.img"
        }
    }
}
#else
enum ManagedImageTransaction {
    static func withRead<T>(library: MirageLibrary, device: VirtualDevice,
                            role: DeviceStorage.ImageFile.Role,
                            whileHoldingDevice deviceLock: DeviceLaunchLock,
                            whileHoldingProfile profileLock: ProfileLaunchLock,
                            body: (Int32, Int64) throws -> T) throws -> T {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func create(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role, expectedSize: Int64,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func update(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock,
                       body: (Int32) throws -> Void) throws {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    @discardableResult
    static func updateResult<T>(library: MirageLibrary, device: VirtualDevice,
                                role: DeviceStorage.ImageFile.Role,
                                whileHoldingDevice deviceLock: DeviceLaunchLock,
                                whileHoldingProfile profileLock: ProfileLaunchLock,
                                expectedSize: Int64? = nil,
                                publishWhen: (T) -> Bool = { _ in true },
                                body: (Int32) throws -> T) throws -> T {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    @discardableResult
    static func updateResultAsync<T>(library: MirageLibrary, device: VirtualDevice,
                                     role: DeviceStorage.ImageFile.Role,
                                     whileHoldingDevice deviceLock: DeviceLaunchLock,
                                     whileHoldingProfile profileLock: ProfileLaunchLock,
                                     expectedSize: Int64? = nil,
                                     publishWhen: (T) -> Bool = { _ in true },
                                     body: (Int32) async throws -> T) async throws -> T {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func validateDeviceDirectory(library: MirageLibrary, device: VirtualDevice,
                                         whileHoldingDevice deviceLock: DeviceLaunchLock,
                                         whileHoldingProfile profileLock: ProfileLaunchLock) throws {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func exists(library: MirageLibrary, device: VirtualDevice,
                       role: DeviceStorage.ImageFile.Role,
                       whileHoldingDevice deviceLock: DeviceLaunchLock,
                       whileHoldingProfile profileLock: ProfileLaunchLock) throws -> Bool {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func size(of descriptor: Int32) throws -> Int64 {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func writeAll(_ descriptor: Int32, data: Data, offset: Int64) throws {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }

    static func copy(from source: Int32, size: Int64, to destination: Int32) throws {
        throw MirageError.invalid("Managed image transactions are unavailable on this platform")
    }
}
#endif

extension Data {
    func u32(_ off: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian }
    }

    func u64(_ off: Int) -> UInt64 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt64.self).littleEndian }
    }

    func u16(_ off: Int) -> UInt16 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt16.self).littleEndian }
    }
}

// MARK: - Raw factory record (Band 9, Band 10)

/// The factory record the Band 9 and Band 10 firmware reads from
/// /dev/factory instead of a littlefs. Offsets are the ones its
/// CheckInfoContent and loadfactoryinfo_main functions use on the record
/// (the firmware reads 1292 bytes): magic at 0, a CRC at 4, then
/// fixed-width fields. The CRC covers bytes 12 ..< 1291 and is a reflected
/// CRC-32 with initial value 0 and no final XOR (found by matching the
/// value the firmware logs, crc32=0x5ad2ce5f, for a record it rejected).
/// Fields Mirage does not know are left empty. Binding keys have no field
/// here, so they cannot be stored.
enum RawInfo {
    static let size = 1292
    static let magic: UInt16 = 0x9A55
    static let crcOffset = 4
    static let bodyOffset = 12
    static let bodyEnd = 1291
    static let mac = (offset: 0x8A, length: 6)
    static let did = (offset: 0x92, length: 9)
    static let psn = (offset: 0x14F, length: 24)

    static func partition(_ part: FactoryPartition, properties: [FactoryIdentity.Property]) throws -> Data {
        func value(_ key: String) -> String? { properties.first { $0.key == key }?.value }
        guard let did = value("ro.factory.did"), !did.isEmpty, did.allSatisfy(\.isNumber),
              did.utf8.count <= RawInfo.did.length else {
            throw MirageError.invalid("The raw factory record holds a device ID of at most \(RawInfo.did.length) decimal digits")
        }
        guard let psn = value("ro.factory.psn"), (1...RawInfo.psn.length).contains(psn.utf8.count) else {
            throw MirageError.invalid("The raw factory record holds a serial of 1–\(RawInfo.psn.length) characters")
        }
        guard let mac = value("ro.factory.mac_bt"), FactoryIdentity.isValidAddress(mac) else {
            throw MirageError.invalid("The raw factory record needs a Bluetooth address (XX:XX:XX:XX:XX:XX)")
        }
        var record = Data(repeating: 0xFF, count: max(size, part.size))
        func put(_ bytes: [UInt8], at field: (offset: Int, length: Int)) {
            let padded = bytes + [UInt8](repeating: 0, count: field.length - bytes.count)
            record.replaceSubrange(field.offset..<(field.offset + field.length), with: padded)
        }
        put(Array(mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }), at: RawInfo.mac)
        put(Array(did.utf8), at: RawInfo.did)
        put(Array(psn.utf8), at: RawInfo.psn)
        record.replaceSubrange(0..<2, with: withUnsafeBytes(of: magic.littleEndian) { Data($0) })
        let crc = crcZeroInit(record.subdata(in: bodyOffset..<bodyEnd))
        record.replaceSubrange(crcOffset..<(crcOffset + 4), with: ImageBuilder.le32(crc))
        return record
    }

    /// Reflected CRC-32 polynomial 0xEDB88320, initial value 0, no final XOR.
    static func crcZeroInit(_ data: Data) -> UInt32 {
        var c: UInt32 = 0
        for byte in data {
            c ^= UInt32(byte)
            for _ in 0..<8 {
                c = c & 1 != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1
            }
        }
        return c
    }

    static func properties(in region: Data) throws -> [FactoryIdentity.Property] {
        let magicValue = UInt16(region[0]) | UInt16(region[1]) << 8
        guard magicValue == magic else {
            throw MirageError.io("No factory record in the partition")
        }
        func text(_ field: (offset: Int, length: Int)) -> String {
            let bytes = region.subdata(in: field.offset..<(field.offset + field.length)).prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let macBytes = region.subdata(in: mac.offset..<(mac.offset + mac.length))
        let macText = macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        return [
            .init(key: "ro.factory.did", value: text(did)),
            .init(key: "ro.factory.psn", value: text(psn)),
            .init(key: "ro.factory.mac_bt", value: macText),
        ]
    }
}

// MARK: - yaffs2 /system (Band 9, Band 10)

/// The yaffs2 tree the Band 9 and Band 10 firmware mounts as /system
/// (`mount -t yaffs -o ro /dev/nand_system /system`). Each package
/// resource file becomes one file at the root, in ota.json order. Written
/// the way the firmware writes it: 2048-byte chunks with inband tags
/// (the last 16 bytes: seq, obj id, chunk id, bytes), 64 chunks per block.
/// The yaffs2 tree the Band 9, Band 10 and Band 9 Pro firmware mounts as /system
/// (`mount -t yaffs -o ro /dev/nand_system /system`). Files and directories are
/// written the way the firmware writes them: 2048-byte chunks with inband tags
/// (the last 16 bytes: seq, obj id, chunk id, bytes), 64 chunks per block.
enum Yaffs2 {
    struct File {
        var name: String
        var url: URL
        var size: Int
        var isDirectory: Bool = false
        var oid: UInt32 = 0
        var parent: UInt32 = 1

        init(name: String, url: URL, size: Int, isDirectory: Bool = false, oid: UInt32 = 0, parent: UInt32 = 1) {
            self.name = name
            self.url = url
            self.size = size
            self.isDirectory = isDirectory
            self.oid = oid
            self.parent = parent
        }
    }

    static let chunkData = 2048 - 16
    static let firstSeq: UInt32 = 0x1001
    static let firstObj: UInt32 = 257
    static let root: UInt32 = 1
    static let typeFile: UInt32 = 1
    static let typeDir: UInt32 = 3
    static let extraHeader: UInt32 = 0x8000_0000
    static let typeShift: UInt32 = 28
    static let fileMode: UInt32 = 0o644
    static let dirMode: UInt32 = 0o755
    static let time: UInt32 = 946_684_800       // 2000-01-01, the files' times
    static let chunksPerBlock = 64

    /// Files and directories for /system. If a "system" directory exists in the
    /// package (e.g. Band 9 Pro), it is traversed recursively. Otherwise, the
    /// package's main_res files are gathered from ota.json.
    static func systemFiles(in dir: URL) throws -> [File] {
        let sysDir = dir.appendingPathComponent("system")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: sysDir.path, isDirectory: &isDir), isDir.boolValue {
            return try walkTree(rootURL: sysDir)
        }
        let manifest = dir.appendingPathComponent("ota.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            let data = try Data(contentsOf: manifest)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sections = json["sections"] as? [[String: Any]] else {
                throw MirageError.invalid("\(manifest.lastPathComponent) lists no sections")
            }
            var files: [File] = []
            for sec in sections where sec["section_type"] as? String == "main_res" {
                guard let name = sec["location_path"] as? String else { continue }
                let url = dir.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                files.append(File(name: name, url: url, size: size))
            }
            return files
        }
        // Fallback: flat non-firmware files in dir
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])) ?? []
        return contents.compactMap { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix("vela_") && !name.hasPrefix(".") && !name.hasSuffix(".json") else { return nil }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return File(name: name, url: url, size: size)
        }
    }

    private static func walkTree(rootURL: URL) throws -> [File] {
        var files: [File] = []
        var nextOID: UInt32 = firstObj
        var dirOIDs: [URL: UInt32] = [rootURL: root]

        func walk(dir: URL, parentOID: UInt32) throws {
            let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for item in items {
                let name = item.lastPathComponent
                guard !name.hasPrefix(".") else { continue }
                let vals = try item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if vals.isDirectory == true {
                    let oid = nextOID
                    nextOID += 1
                    dirOIDs[item] = oid
                    files.append(File(name: name, url: item, size: 0, isDirectory: true, oid: oid, parent: parentOID))
                    try walk(dir: item, parentOID: oid)
                } else {
                    let oid = nextOID
                    nextOID += 1
                    let sz = vals.fileSize ?? 0
                    files.append(File(name: name, url: item, size: sz, isDirectory: false, oid: oid, parent: parentOID))
                }
            }
        }
        try walk(dir: rootURL, parentOID: root)
        return files
    }

    /// Pages the tree occupies: one header chunk plus data chunks per file.
    static func pageCount(_ files: [File]) throws -> Int {
        files.reduce(0) { total, file in
            total + 1 + (file.isDirectory ? 0 : (file.size + chunkData - 1) / chunkData)
        }
    }

    /// Calls `emit` with each 2048-byte page (chunk data, then its tags).
    static func forEachPage(_ files: [File], _ emit: (Data) throws -> Void) throws {
        var index = 0
        func page(oid: UInt32, cid: UInt32, nbytes: UInt32, data: Data) throws {
            var out = data
            out.append(Data(repeating: 0xFF, count: chunkData - data.count))
            let seq = firstSeq + UInt32(index / chunksPerBlock)
            out.append(contentsOf: [seq, oid, cid, nbytes].flatMap { le32($0) })
            try emit(out)
            index += 1
        }
        for (i, file) in files.enumerated() {
            let oid = file.oid != 0 ? file.oid : (firstObj + UInt32(i))
            let parent = file.parent
            if file.isDirectory {
                let hdr = header(type: typeDir, parent: parent, name: file.name, size: 0xFFFF_FFFF, mode: dirMode)
                try page(oid: oid | (typeDir << typeShift), cid: extraHeader | parent,
                         nbytes: 0, data: hdr)
            } else {
                let hdr = header(type: typeFile, parent: parent, name: file.name, size: file.size, mode: fileMode)
                try page(oid: oid | (typeFile << typeShift), cid: extraHeader | parent,
                         nbytes: UInt32(truncatingIfNeeded: file.size), data: hdr)
                let handle = try FileHandle(forReadingFrom: file.url)
                defer { try? handle.close() }
                var cid: UInt32 = 1
                while let data = try handle.read(upToCount: chunkData), !data.isEmpty {
                    try page(oid: oid, cid: cid, nbytes: UInt32(data.count), data: data)
                    cid += 1
                }
            }
        }
    }

    /// The header chunk: type, parent, name, mode and times, size, and
    /// the fields the firmware expects; unused bytes are 0xFF.
    static func header(type: UInt32, parent: UInt32, name: String, size: Int, mode: UInt32) -> Data {
        var h = Data(repeating: 0xFF, count: chunkData)
        func put32(_ v: UInt32, at off: Int) { h.replaceSubrange(off..<(off + 4), with: le32(v)) }
        put32(type, at: 0)
        put32(parent, at: 4)
        let raw = Array(name.utf8.prefix(255))
        h.replaceSubrange(10..<266, with: raw + [UInt8](repeating: 0, count: 256 - raw.count))
        for (i, v) in [mode, 0, 0, time, time, time].enumerated() { put32(v, at: 268 + 4 * i) }
        put32(UInt32(truncatingIfNeeded: size), at: 292)
        put32(0xFFFF_FFFF, at: 296)
        for (i, v) in [0, time, 0, time, 0, time, 0].enumerated() { put32(UInt32(v), at: 460 + 4 * i) }
        put32(0, at: 488)
        put32(type == typeDir ? 0 : UInt32(truncatingIfNeeded: size >> 32), at: 496)
        put32(0, at: 504)
        put32(0, at: 508)
        return h
    }

    static func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
}

enum P65Record {
    static let size = 256
    static let mac = (offset: 8, length: 6)
    static let did = (offset: 14, length: 8)
    static let key = (offset: 22, length: 16)
    static let psn = (offset: 39, length: 20)
    static let fsn = (offset: 63, length: 14)
    static let sku = (offset: 77, length: 9)

    static func partition(_ part: FactoryPartition, properties: [FactoryIdentity.Property]) throws -> Data {
        func value(_ key: String) -> String? { properties.first { $0.key == key }?.value }
        guard let didStr = value("ro.factory.did"), let didVal = UInt64(didStr) else {
            throw MirageError.invalid("The p65 factory record needs a numeric device ID")
        }
        guard let psn = value("ro.factory.psn"), !psn.isEmpty else {
            throw MirageError.invalid("The p65 factory record needs a serial (ro.factory.psn)")
        }
        guard let mac = value("ro.factory.mac_bt"), FactoryIdentity.isValidAddress(mac) else {
            throw MirageError.invalid("The p65 factory record needs a Bluetooth address (XX:XX:XX:XX:XX:XX)")
        }
        let keyValue = value("ro.factory.key") ?? "0123456789ABCDEF"
        let fsnValue = value("ro.factory.fsn") ?? "QEMU1502P00001"
        let skuValue = value("ro.factory.sku") ?? "M2509W1"

        var record = Data(repeating: 0, count: max(size, part.size))
        func put(_ bytes: [UInt8], at field: (offset: Int, length: Int), padWith: UInt8 = 0) {
            var slice = Array(bytes.prefix(field.length))
            if slice.count < field.length {
                slice += [UInt8](repeating: padWith, count: field.length - slice.count)
            }
            record.replaceSubrange(field.offset..<(field.offset + field.length), with: slice)
        }
        put(Array(mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }), at: Self.mac)
        let didBE = withUnsafeBytes(of: didVal.bigEndian) { Array($0) }
        put(didBE, at: Self.did)
        put(Array(keyValue.utf8), at: Self.key, padWith: UInt8(ascii: "0"))
        put(Array(psn.utf8), at: Self.psn)
        put(Array(fsnValue.utf8), at: Self.fsn)
        put(Array(skuValue.utf8), at: Self.sku)
        return record
    }

    static func properties(in region: Data) throws -> [FactoryIdentity.Property] {
        guard region.count >= size else { throw MirageError.io("No factory record in the partition") }
        let macBytes = region.subdata(in: mac.offset..<(mac.offset + mac.length))
        let macText = macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        let didVal = region.subdata(in: did.offset..<(did.offset + did.length)).withUnsafeBytes {
            $0.load(as: UInt64.self).bigEndian
        }
        func text(_ field: (offset: Int, length: Int)) -> String {
            let bytes = region.subdata(in: field.offset..<(field.offset + field.length)).prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return [
            .init(key: "ro.factory.did", value: String(didVal)),
            .init(key: "ro.factory.psn", value: text(psn)),
            .init(key: "ro.factory.mac_bt", value: macText),
            .init(key: "ro.factory.key", value: text(key)),
            .init(key: "ro.factory.fsn", value: text(fsn)),
            .init(key: "ro.factory.sku", value: text(sku)),
        ]
    }
}
