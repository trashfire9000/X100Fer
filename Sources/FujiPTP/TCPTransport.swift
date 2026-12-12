import Foundation
import Network

/// Abstract byte-stream transport for Fujifilm PTP/IP so the protocol engine can be
/// unit-tested deterministically against a mock camera and run on iOS/macOS over Network.framework.
public protocol FujiByteTransport: AnyObject, Sendable {
    func connect(host: String, port: UInt16, pinToWiFi: Bool, timeoutSeconds: Double) async throws
    func send(_ data: Data) async throws
    func receiveExact(_ byteCount: Int, timeoutSeconds: Double) async throws -> Data
    func close() async
}

/// Thread-safe one-shot gate to guarantee CheckedContinuation is never resumed twice.
private final class OnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

/// Apple Network.framework TCP transport with TCP_NODELAY and optional Wi-Fi interface pinning.
/// Pinning to `.wifi` while prohibiting `.cellular` avoids iOS stalling or misrouting requests to
/// `192.168.0.1` when the X100F Wi-Fi AP has no internet access.
public final class NetworkFrameworkTransport: FujiByteTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.x100fer.transport", qos: .userInitiated)
    private let stateLock = NSLock()
    private var connection: NWConnection?
    private var readBuffer = Data()
    private var isClosed = false

    public init() {}

    public func connect(host: String, port: UInt16, pinToWiFi: Bool, timeoutSeconds: Double) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw FujiError.connectionFailed("Invalid TCP port \(port)")
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.connectionTimeout = max(2, Int(timeoutSeconds))

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        if pinToWiFi {
            params.requiredInterfaceType = .wifi
            params.prohibitedInterfaceTypes = [.cellular]
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        installConnection(conn)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceBox(continuation)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                conn.cancel()
                once.resume(throwing: FujiError.timeout("TCP connect to \(host):\(port)"))
            }
            timer.resume()

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    timer.cancel()
                    conn.stateUpdateHandler = nil
                    once.resume(returning: ())
                case let .failed(error):
                    timer.cancel()
                    conn.stateUpdateHandler = nil
                    once.resume(throwing: FujiError.connectionFailed(error.localizedDescription))
                case let .waiting(error):
                    // Keep waiting until timeout in case Wi-Fi interface is still coming up,
                    // unless it's an immediate permanent refusal.
                    if case let .posix(code) = error, code == .ECONNREFUSED {
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        conn.cancel()
                        once.resume(throwing: FujiError.connectionFailed("Connection refused at \(host):\(port)"))
                    }
                case .cancelled:
                    timer.cancel()
                    conn.stateUpdateHandler = nil
                    once.resume(throwing: FujiError.cancelled)
                default:
                    break
                }
            }

            conn.start(queue: queue)
        }
    }

    public func send(_ data: Data) async throws {
        guard let conn = currentConnection() else {
            throw FujiError.notConnected
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceBox(continuation)
            conn.send(content: data, completion: .contentProcessed { error in
                if let error = error {
                    once.resume(throwing: FujiError.connectionFailed(error.localizedDescription))
                } else {
                    once.resume(returning: ())
                }
            })
        }
    }

    public func receiveExact(_ byteCount: Int, timeoutSeconds: Double) async throws -> Data {
        guard byteCount > 0 else { return Data() }

        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while true {
            if let ready = takeBufferedBytes(byteCount) {
                return ready
            }

            let remainingTimeout = deadline.timeIntervalSinceNow
            if remainingTimeout <= 0 {
                throw FujiError.timeout("reading \(byteCount) bytes")
            }

            let chunk = try await receiveNextChunk(
                minBytes: 1,
                maxBytes: max(65_536, byteCount),
                timeoutSeconds: remainingTimeout
            )
            if chunk.isEmpty {
                throw FujiError.connectionClosedByCamera
            }
            appendToBuffer(chunk)
        }
    }

    public func close() async {
        let conn = detachConnection()
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    // MARK: - Helpers

    private func installConnection(_ conn: NWConnection) {
        stateLock.lock()
        self.connection = conn
        self.readBuffer.removeAll(keepingCapacity: true)
        self.isClosed = false
        stateLock.unlock()
    }

    private func detachConnection() -> NWConnection? {
        stateLock.lock()
        let conn = connection
        connection = nil
        isClosed = true
        readBuffer.removeAll(keepingCapacity: false)
        stateLock.unlock()
        return conn
    }

    private func currentConnection() -> NWConnection? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed ? nil : connection
    }

    private func takeBufferedBytes(_ count: Int) -> Data? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard readBuffer.count >= count else { return nil }
        let start = readBuffer.startIndex
        let end = start + count
        let slice = Data(readBuffer[start..<end])
        readBuffer.removeSubrange(start..<end)
        return slice
    }

    private func appendToBuffer(_ chunk: Data) {
        stateLock.lock()
        readBuffer.append(chunk)
        stateLock.unlock()
    }

    private func receiveNextChunk(minBytes: Int, maxBytes: Int, timeoutSeconds: Double) async throws -> Data {
        guard let conn = currentConnection() else {
            throw FujiError.notConnected
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = OnceBox(continuation)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                once.resume(throwing: FujiError.timeout("waiting for socket data"))
            }
            timer.resume()

            conn.receive(minimumIncompleteLength: minBytes, maximumLength: maxBytes) { data, _, isComplete, error in
                timer.cancel()
                if let error = error {
                    once.resume(throwing: FujiError.connectionFailed(error.localizedDescription))
                    return
                }
                if let data = data, !data.isEmpty {
                    once.resume(returning: data)
                    return
                }
                if isComplete {
                    once.resume(throwing: FujiError.connectionClosedByCamera)
                    return
                }
                once.resume(returning: Data())
            }
        }
    }
}
