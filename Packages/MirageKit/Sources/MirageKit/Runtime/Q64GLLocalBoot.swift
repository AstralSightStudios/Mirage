import Foundation

extension DeviceSession {
    /// Starts the isolated Q64GL emulator profile, not a physical-hardware profile.
    public func startLocalQ64GL() async throws {
        let snapshot = try await DeviceStorage(library: library).inspectOffline(deviceID: deviceID)
        let profile = snapshot.profile
        let device = snapshot.device
        let root = library.root.standardizedFileURL.resolvingSymlinksInPath()
        guard let runtimeRoot = ProcessInfo.processInfo.environment["MIRAGE_Q64GL_LOCAL_ROOT"],
              root.path == URL(fileURLWithPath: runtimeRoot).appendingPathComponent("Library").path,
              profile.id == "q64gl-q63-test", profile.qemuBoard == "q64gl",
              library.firmware(device.firmwareID)?.product == "miwear.watch.q64gl",
              snapshot.factoryError == nil, snapshot.partitionsError == nil,
              let emmc = profile.storage.emmc, let sensor = profile.storage.sensorNORSize,
              snapshot.partitions.map(\.name) == emmc.romfs + emmc.blank.map(\.name),
              let qemu = QEMULocator.locate(),
              qemu.standardizedFileURL.path == URL(fileURLWithPath: runtimeRoot)
                .appendingPathComponent("qemu-build/qemu-system-arm").path else {
            throw MirageError.invalid("Local Q64GL requires the isolated library, verified partition table, and local emulator")
        }
        let (bytes, overflow) = Int64(emmc.sizeGiB).multipliedReportingOverflow(by: 1 << 30)
        guard !overflow, bytes > 0 else { throw MirageError.invalid("Invalid Q64GL eMMC size") }
        let requirements = DeviceStorage.VerificationRequirements(
            expectedProfile: profile, imageByteCounts: [.emmc: bytes, .sensorNOR: Int64(sensor)],
            contentFirmwareID: device.firmwareID, factoryProperties: snapshot.factoryProperties,
            library: library, deviceID: device.id)
        try await start(qemu: qemu, requiredStorage: requirements)
    }
}
