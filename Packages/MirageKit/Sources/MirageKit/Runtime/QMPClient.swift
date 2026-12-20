import Foundation

/// QEMU Machine Protocol client (JSON lines over a unix socket).
public final class QMPClient: @unchecked Sendable {
    private let socket: StreamSocket
    private let lock = NSLock()
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private var pendingTimeouts: [Int: Task<Void, Never>] = [:]
    private var nextID = 1
    private var closed = false
    private var eventHandler: (@Sendable (String, [String: Any]) -> Void)?
    private var closeHandler: (@Sendable () -> Void)?

    private init(socket: StreamSocket) {
        self.socket = socket
    }

    public static func connect(path: String, timeout: TimeInterval = 10) async throws -> QMPClient {
        try await connect(.unix(path), timeout: timeout)
    }

    public static func connect(_ endpoint: QEMUEndpoint, timeout: TimeInterval = 10) async throws -> QMPClient {
        let s = try await StreamSocket.connect(endpoint, timeout: timeout)
        let client = QMPClient(socket: s)
        // a monitor that already has a client never greets
        s.setReadTimeout(3)
        let greeting = try client.readLineBlocking()
        s.setReadTimeout(0)
        guard let obj = try JSONSerialization.jsonObject(with: greeting) as? [String: Any], obj["QMP"] != nil else {
            throw MirageError.protocolError("Unexpected QMP greeting")
        }
        client.startReader()
        _ = try await client.execute("qmp_capabilities")
        return client
    }

    public func onEvent(_ handler: @escaping @Sendable (String, [String: Any]) -> Void) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    public func onClose(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        closeHandler = handler
        lock.unlock()
    }

    private var buffer = Data()

    private func readLineBlocking() throws -> Data {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[(nl + 1)...])
                return Data(line)
            }
            let chunk = try socket.read()
            if chunk.isEmpty { throw MirageError.io("QMP connection closed") }
            buffer.append(chunk)
        }
    }

    private func startReader() {
        let t = Thread { [weak self] in
            while let self {
                guard let line = try? self.readLineBlocking() else { break }
                self.dispatch(line)
            }
            self?.finish()
        }
        t.name = "QMP reader"
        t.start()
    }

    private func dispatch(_ line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if let event = obj["event"] as? String {
            lock.lock()
            let h = eventHandler
            lock.unlock()
            h?(event, obj["data"] as? [String: Any] ?? [:])
            return
        }
        guard let id = obj["id"] as? Int else { return }
        if let err = obj["error"] as? [String: Any] {
            finishRequest(id, result: .failure(
                MirageError.protocolError(err["desc"] as? String ?? "QMP error")
            ))
        } else {
            finishRequest(id, result: .success(obj["return"] ?? [:]))
        }
    }

    private func finishRequest(_ id: Int, result: Result<Any, Error>) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        let timeout = pendingTimeouts.removeValue(forKey: id)
        lock.unlock()
        timeout?.cancel()
        guard let continuation else { return }
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func finish() {
        lock.lock()
        closed = true
        let waiting = pending
        let timeouts = Array(pendingTimeouts.values)
        pending.removeAll()
        pendingTimeouts.removeAll()
        let h = closeHandler
        lock.unlock()
        timeouts.forEach { $0.cancel() }
        for c in waiting.values { c.resume(throwing: MirageError.io("QMP connection closed")) }
        h?()
    }

    @discardableResult
    public func execute(_ command: String, _ arguments: [String: Any]? = nil,
                        timeout: TimeInterval? = nil) async throws -> Any {
        if let timeout, (!timeout.isFinite || timeout < 0) {
            throw MirageError.invalid("QMP timeout must be a finite non-negative interval")
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any, Error>) in
            lock.lock()
            if closed {
                lock.unlock()
                cont.resume(throwing: MirageError.io("QMP connection closed"))
                return
            }
            let id = nextID
            nextID += 1
            pending[id] = cont
            lock.unlock()
            if let timeout {
                let scaled = timeout * 1_000_000_000
                let nanoseconds = scaled >= Double(UInt64.max) ? UInt64.max : UInt64(scaled)
                let timer = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: nanoseconds)
                    guard !Task.isCancelled else { return }
                    self?.finishRequest(
                        id,
                        result: .failure(MirageError.io("QMP command \(command) timed out after \(timeout) seconds"))
                    )
                }
                lock.lock()
                let stillPending = pending[id] != nil
                if stillPending { pendingTimeouts[id] = timer }
                lock.unlock()
                if !stillPending { timer.cancel() }
            }
            var msg: [String: Any] = ["execute": command, "id": id]
            if let arguments { msg["arguments"] = arguments }
            do {
                var data = try JSONSerialization.data(withJSONObject: msg)
                data.append(0x0A)
                try socket.write(data)
            } catch {
                finishRequest(id, result: .failure(error))
            }
        }
    }

    #if DEBUG
    var pendingRequestCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }
    #endif

    public func close() {
        socket.close()
    }

    // MARK: Conveniences

    /// Runs a human monitor (HMP) command and returns its text output.
    public func hmp(_ commandLine: String) async throws -> String {
        try await execute("human-monitor-command", ["command-line": commandLine]) as? String ?? ""
    }

    public func status() async throws -> (running: Bool, status: String) {
        let r = try await execute("query-status") as? [String: Any] ?? [:]
        return (r["running"] as? Bool ?? false, r["status"] as? String ?? "unknown")
    }

    public func key(_ qcode: String, down: Bool) async throws {
        try await execute("input-send-event", ["events": [
            ["type": "key", "data": ["down": down, "key": ["type": "qcode", "data": qcode]]],
        ]])
    }

    /// Absolute pointer event; x and y in 0...1 of the panel.
    public func touch(x: Double, y: Double, down: Bool?) async throws {
        var events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": Int(max(0, min(1, x)) * 32767)]],
            ["type": "abs", "data": ["axis": "y", "value": Int(max(0, min(1, y)) * 32767)]],
        ]
        if let down {
            events.append(["type": "btn", "data": ["down": down, "button": "left"]])
        }
        try await execute("input-send-event", ["events": events])
    }

    public func qomGet(_ path: String, _ property: String) async throws -> Any {
        try await execute("qom-get", ["path": path, "property": property])
    }

    public func qomSet(_ path: String, _ property: String, _ value: Any) async throws {
        try await execute("qom-set", ["path": path, "property": property, "value": value])
    }

    /// The emulated battery: charge (percent) and whether a charger is plugged in.
    public func battery() async throws -> BatteryState {
        let level = try await qomGet("/machine", "battery-level")
        let charging = try await qomGet("/machine", "battery-charging")
        return BatteryState(level: (level as? NSNumber)?.intValue ?? 0,
                            charging: (charging as? NSNumber)?.boolValue ?? false)
    }

    public func setBattery(_ state: BatteryState) async throws {
        try await qomSet("/machine", "battery-level", max(0, min(100, state.level)))
        try await qomSet("/machine", "battery-charging", state.charging)
    }

    public func screendump(to path: String) async throws {
        try await execute("screendump", ["filename": path, "format": "png"])
    }
}
