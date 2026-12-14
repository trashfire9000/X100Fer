import Foundation

/// Configuration for connecting to a Fujifilm camera over Wi-Fi.
public struct FujiClientConfiguration: Sendable, Equatable {
    public var host: String
    public var port: UInt16
    public var clientName: String
    public var pinToWiFi: Bool
    public var connectTimeoutSeconds: Double
    public var ioTimeoutSeconds: Double
    public var approvalTimeoutSeconds: Double
    public var chunkSize: UInt32

    public init(
        host: String = FujiConstants.defaultHost,
        port: UInt16 = FujiConstants.commandPort,
        clientName: String = "X100Fer",
        pinToWiFi: Bool = true,
        connectTimeoutSeconds: Double = 8.0,
        ioTimeoutSeconds: Double = 15.0,
        approvalTimeoutSeconds: Double = 45.0,
        chunkSize: UInt32 = FujiConstants.defaultChunkSize
    ) {
        self.host = host
        self.port = port
        self.clientName = clientName
        self.pinToWiFi = pinToWiFi
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.ioTimeoutSeconds = ioTimeoutSeconds
        self.approvalTimeoutSeconds = approvalTimeoutSeconds
        self.chunkSize = chunkSize
    }
}

/// High-level async Fujifilm PTP/IP-USB client targeting the X100F (and other X-Processor Pro /
/// legacy Fujifilm Wi-Fi cameras).
///
/// All camera I/O is strictly serialized across `await` boundaries via an internal FIFO async lock
/// so thumbnails, object queries, and full-res `GetPartialObject` downloads never interleave bytes
/// on the single command socket (TCP 55740).
public actor FujiClient {
    public typealias LogHandler = @Sendable (String) -> Void
    public typealias StatusHandler = @Sendable (String) -> Void
    public typealias ProgressHandler = @Sendable (TransferProgress) -> Void

    private let transportFactory: @Sendable () -> FujiByteTransport
    private var transport: FujiByteTransport?
    private var config: FujiClientConfiguration

    // Non-reentrant FIFO async mutex state (actor-isolated).
    // Swift actors are reentrant across `await`, so without this queue concurrent callers
    // (e.g. grid cells fetching thumbnails) would interleave reads/writes on TCP 55740.
    private var isIOLocked = false
    private var ioWaiters: [CheckedContinuation<Void, Never>] = []

    private var sessionID: UInt32 = 0
    private var transactionID: UInt32 = 1

    public private(set) var sessionInfo: FujiSessionInfo?
    public private(set) var cameraState: FujiCameraState = .unknown
    public private(set) var objectCount: Int = 0
    public private(set) var remoteVersion: UInt32?
    public private(set) var remoteImageViewVersion: UInt32?
    public private(set) var objectHandles: [UInt32] = []

    private var logHandler: LogHandler?

    public init(
        configuration: FujiClientConfiguration = FujiClientConfiguration(),
        transportFactory: @escaping @Sendable () -> FujiByteTransport = { NetworkFrameworkTransport() },
        onLog: LogHandler? = nil
    ) {
        self.config = configuration
        self.transportFactory = transportFactory
        self.logHandler = onLog
    }

    public var isConnected: Bool {
        transport != nil && sessionInfo != nil
    }

    private func acquireIOLock() async {
        if !isIOLocked {
            isIOLocked = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioWaiters.append(continuation)
        }
    }

    private func releaseIOLock() {
        if !ioWaiters.isEmpty {
            let next = ioWaiters.removeFirst()
            next.resume()
        } else {
            isIOLocked = false
        }
    }

    private func withIOLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquireIOLock()
        defer { releaseIOLock() }
        return try await body()
    }

    // MARK: - Connection & Session Setup

    /// Connects to the camera, runs the Fujifilm InitCommandRequest handshake, opens a PTP session,
    /// waits for the user to tap OK on the camera if prompted, and configures image browsing mode.
    public func connect(
        configuration: FujiClientConfiguration? = nil,
        onStatus: StatusHandler? = nil
    ) async throws -> FujiSessionInfo {
        try await withIOLock {
            if let updated = configuration {
                self.config = updated
            }

            if transport != nil {
                await disconnectUnlocked()
            }

            let conn = transportFactory()
            self.transport = conn
            self.sessionID = 0
            self.transactionID = 1
            self.cameraState = .unknown
            self.objectCount = 0
            self.remoteVersion = nil
            self.remoteImageViewVersion = nil
            self.objectHandles = []

            do {
                onStatus?("Connecting to \(config.host):\(config.port)...")
                log("TCP connect \(config.host):\(config.port) (pinToWiFi=\(config.pinToWiFi))")
                do {
                    try await conn.connect(
                        host: config.host,
                        port: config.port,
                        pinToWiFi: config.pinToWiFi,
                        timeoutSeconds: config.connectTimeoutSeconds
                    )
                } catch {
                    log("Initial TCP connect failed (\(error.localizedDescription)); retrying in 500ms...")
                    await conn.close()
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try await conn.connect(
                        host: config.host,
                        port: config.port,
                        pinToWiFi: config.pinToWiFi,
                        timeoutSeconds: config.connectTimeoutSeconds
                    )
                }

                // 1. Fujifilm InitCommandRequest (82 bytes)
                onStatus?("Handshaking with camera...")
                let initResp = try await performHandshakeUnlocked(clientName: config.clientName)
                log("Connected to camera: \(initResp.cameraName) (len=\(initResp.length))")

                // Fujifilm cameras require >= 50ms between InitCommandAck and OpenSession.
                try await Task.sleep(nanoseconds: 50_000_000)

                // 2. OpenSession (Fujifilm starts OpenSession at transaction ID 1)
                sessionID = 1
                transactionID = 1
                onStatus?("Opening PTP session...")
                let openResp = try await sendCommandUnlocked(
                    .openSession,
                    params: [sessionID],
                    allowCodes: [.ok, .sessionAlreadyOpened]
                )
                log(String(format: "OpenSession -> 0x%04X", openResp.responseCode))

                // 3. Poll initial events (0xD212) and wait if camera shows OK/Allow prompt.
                try await pollEventsUnlocked()
                if cameraState == .waitForAccess || cameraState == .unknown {
                    onStatus?("Press OK on your X100F to allow connection...")
                    log("Waiting for user approval on camera...")
                    let approvalDeadline = Date().addingTimeInterval(config.approvalTimeoutSeconds)
                    while cameraState == .waitForAccess || cameraState == .unknown {
                        if Task.isCancelled { throw FujiError.cancelled }
                        if Date() >= approvalDeadline {
                            throw FujiError.timeout("waiting for OK confirmation on camera")
                        }
                        try await Task.sleep(nanoseconds: 150_000_000)
                        try await pollEventsUnlocked()
                    }
                }
                log("Camera state: \(cameraState) (objects=\(objectCount))")

                // 4. Read optional remote version properties (0xDF25, 0xDF24)
                remoteImageViewVersion = try await readOptionalUInt32PropUnlocked(.remoteGetObjectVersion)
                remoteVersion = try await readOptionalUInt32PropUnlocked(.remoteVersion)
                if let rv = remoteVersion {
                    log(String(format: "RemoteVersion (0xDF24): 0x%X", rv))
                }
                if let riv = remoteImageViewVersion {
                    log(String(format: "RemoteGetObjectVersion (0xDF25): 0x%X", riv))
                }

                // 5. Negotiate ClientState (0xDF01) and version properties for gallery browsing.
                onStatus?("Configuring gallery mode...")
                try await configureGallerySessionUnlocked()

                // 6. Resolve object handles (1...N for Fujifilm Wi-Fi, with GetObjectHandles fallback).
                if objectCount > 0 {
                    objectHandles = (1...UInt32(objectCount)).map { $0 }
                } else {
                    objectHandles = (try? await fetchObjectHandlesFallbackUnlocked()) ?? []
                    objectCount = objectHandles.count
                }

                let info = FujiSessionInfo(
                    cameraName: initResp.cameraName,
                    cameraState: cameraState,
                    objectCount: objectCount,
                    remoteVersion: remoteVersion,
                    remoteImageViewVersion: remoteImageViewVersion
                )
                self.sessionInfo = info
                onStatus?("Connected to \(initResp.cameraName) (\(objectCount) photos)")
                return info
            } catch {
                await cleanupTransportUnlocked()
                throw error
            }
        }
    }

    /// Gracefully closes the PTP session, sends Fujifilm's 8-byte goodbye packet, and closes TCP.
    public func disconnect() async {
        await withIOLock {
            await disconnectUnlocked()
        }
    }

    // MARK: - Gallery Operations

    /// Returns object handles ordered newest-first (highest handle first) or oldest-first.
    public func handles(newestFirst: Bool = true) -> [UInt32] {
        newestFirst ? Array(objectHandles.reversed()) : objectHandles
    }

    /// Fetches an object's PTPObjectInfo metadata.
    /// Set `enableExactSize = true` only when you need the real JPEG size (e.g., before downloading);
    /// leaving `0xD227 = 0` keeps gallery thumbnail requests fast.
    public func fetchObjectInfo(handle: UInt32, enableExactSize: Bool = false) async throws -> PTPObjectInfo {
        try await withIOLock {
            if enableExactSize {
                _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 1)
            }
            do {
                let result = try await sendCommandUnlocked(.getObjectInfo, params: [handle])
                let info = try PTPObjectInfo.decode(handle: handle, from: result.data)
                if enableExactSize {
                    _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 0)
                }
                return info
            } catch {
                if enableExactSize {
                    _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 0)
                }
                throw error
            }
        }
    }

    /// Fetches the embedded JPEG thumbnail for a photo handle.
    public func fetchThumbnail(handle: UInt32) async throws -> Data {
        try await withIOLock {
            // Query GetObjectInfo first when remoteVersion is present (required on newer Fujifilm
            // bodies to avoid GetThumb blocking) or if GetThumb alone fails.
            if let rv = remoteVersion, rv > 0x0002_0006 {
                _ = try? await sendCommandUnlocked(.getObjectInfo, params: [handle])
            }
            let result: CommandResult
            do {
                result = try await sendCommandUnlocked(.getThumb, params: [handle])
            } catch {
                // Retry once after priming object metadata with GetObjectInfo.
                log("GetThumb #\(handle) failed (\(error.localizedDescription)); retrying after GetObjectInfo...")
                _ = try? await sendCommandUnlocked(.getObjectInfo, params: [handle])
                result = try await sendCommandUnlocked(.getThumb, params: [handle])
            }
            guard result.data.count >= 100 else {
                throw FujiError.emptyPayload(handle: handle)
            }
            return result.data
        }
    }

    /// Downloads a full-resolution photo via Fujifilm's `GetPartialObject` (`0x101B`) loop.
    /// Sets `0xD227 = 1` before `GetObjectInfo` so the camera reports the true full-res file size,
    /// requests up to `chunkSize` (default 16 MiB) per PTP transaction while streaming incoming
    /// payload bytes in 128 KiB slices for live progress and per-slice timeouts, handles short
    /// replies by advancing by actual bytes received, falls back to 1 MiB on large-chunk PTP
    /// rejection, and resets `0xD227 = 0` afterward.
    public func downloadPhoto(
        handle: UInt32,
        chunkSize: UInt32? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> DownloadedPhoto {
        try await withIOLock {
            var effectiveChunk = max(65_536, chunkSize ?? config.chunkSize)

            try await pollEventsUnlocked()
            _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 1)

            var didResetFlag = false
            func resetExactSizeFlag() async {
                guard !didResetFlag else { return }
                didResetFlag = true
                _ = try? await pollEventsUnlocked()
                _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 0)
            }

            do {
                let infoResp = try await sendCommandUnlocked(.getObjectInfo, params: [handle])
                let info = try PTPObjectInfo.decode(handle: handle, from: infoResp.data)

                if !info.isJPEG {
                    _ = try? await setPropUInt16Unlocked(.enableCorrectFileSize, value: 0)
                }

                let totalBytes = Int(info.compressedSize)
                guard totalBytes > 0, totalBytes < 256 * 1024 * 1024 else {
                    throw FujiError.invalidPacket("Unexpected object size \(info.compressedSize) bytes for #\(handle)")
                }

                var output = Data()
                output.reserveCapacity(min(totalBytes, 32 * 1024 * 1024))

                let startTime = Date()
                var offset: UInt32 = 0
                var chunkRequests = 0

                while Int(offset) < totalBytes {
                    if Task.isCancelled {
                        throw FujiError.cancelled
                    }

                    let remaining = UInt32(totalBytes) - offset
                    let requestSize = min(remaining, effectiveChunk)
                    var chunkBytesReceived: UInt32 = 0

                    do {
                        chunkRequests += 1
                        _ = try await sendStreamingCommandUnlocked(
                            .getPartialObject,
                            params: [handle, offset, requestSize],
                            allowCodes: [.ok]
                        ) { slice in
                            output.append(slice)
                            let sliceCount = UInt32(slice.count)
                            chunkBytesReceived += sliceCount
                            offset += sliceCount

                            let elapsed = Date().timeIntervalSince(startTime)
                            onProgress?(TransferProgress(
                                handle: handle,
                                filename: info.filename,
                                bytesReceived: output.count,
                                totalBytes: totalBytes,
                                elapsedSeconds: elapsed
                            ))
                        }
                    } catch let FujiError.ptpError(op, code)
                        where effectiveChunk > FujiConstants.fallbackChunkSize && chunkBytesReceived == 0 {
                        log(String(
                            format: "GetPartialObject (%u bytes) returned PTP 0x%04X for op 0x%04X; falling back to 1 MiB chunks.",
                            requestSize,
                            code,
                            op
                        ))
                        effectiveChunk = FujiConstants.fallbackChunkSize
                        continue
                    }

                    if chunkBytesReceived == 0 {
                        throw FujiError.emptyPayload(handle: handle)
                    }
                }

                if info.isJPEG {
                    let hasSOI = output.count >= 2 && output[output.startIndex] == 0xFF && output[output.startIndex + 1] == 0xD8
                    if !hasSOI {
                        log("Warning: \(info.filename) did not begin with JPEG SOI (0xFFD8)")
                    }
                }

                let duration = Date().timeIntervalSince(startTime)
                log(String(
                    format: "Downloaded %@ (%.2f MB in %.2fs = %.2f MB/s, %d req%@)",
                    info.filename,
                    Double(output.count) / 1_048_576.0,
                    duration,
                    duration > 0 ? (Double(output.count) / 1_048_576.0) / duration : 0,
                    chunkRequests,
                    chunkRequests == 1 ? "" : "s"
                ))

                await resetExactSizeFlag()
                return DownloadedPhoto(
                    info: info,
                    data: output,
                    durationSeconds: duration,
                    chunkRequests: chunkRequests
                )
            } catch {
                await resetExactSizeFlag()
                throw error
            }
        }
    }

    @discardableResult
    public func pollEvents() async throws -> [FujiEvent] {
        try await withIOLock {
            try await pollEventsUnlocked()
        }
    }

    // MARK: - Protocol Internals (Caller MUST hold ioLock)

    private func disconnectUnlocked() async {
        guard let conn = transport else { return }
        log("Disconnecting...")
        _ = try? await sendCommandUnlocked(.closeSession, params: [], allowCodes: [.ok, .sessionNotOpen])
        _ = try? await conn.send(FujiConstants.goodbyePacket)
        await cleanupTransportUnlocked()
    }

    private func performHandshakeUnlocked(clientName: String) async throws -> FujiInitResponse {
        guard let conn = transport else { throw FujiError.notConnected }
        let request = FujiInitRequest(clientName: clientName).encode()
        try await conn.send(request)

        let lengthBytes = try await conn.receiveExact(4, timeoutSeconds: config.ioTimeoutSeconds)
        var lengthReader = BinaryReader(lengthBytes)
        let packetLength = Int(try lengthReader.readUInt32())
        guard packetLength >= 8, packetLength <= 4096 else {
            throw FujiError.invalidPacket("Unexpected InitCommandAck length \(packetLength)")
        }

        let rest = try await conn.receiveExact(packetLength - 4, timeoutSeconds: config.ioTimeoutSeconds)
        var full = Data(capacity: packetLength)
        full.append(lengthBytes)
        full.append(rest)
        return try FujiInitResponse.decode(from: full)
    }

    private func configureGallerySessionUnlocked() async throws {
        // Choose ClientState prioritizing the camera's reported mode so Browse Camera
        // (fullAccess = 2) always configures viewAllImages instead of getting stuck in remoteMode.
        let desiredClientState: FujiClientState
        switch cameraState {
        case .multipleTransfer:
            desiredClientState = .viewMultiple
        case .fullAccess:
            desiredClientState = .viewAllImages
        case .pcAutoSave:
            desiredClientState = .oldRemote
        case .remoteAccess:
            desiredClientState = .remoteMode
        default:
            desiredClientState = (remoteVersion != nil) ? .remoteMode : .viewAllImages
        }

        log("Setting ClientState (0xDF01) -> \(desiredClientState.rawValue) (cameraState=\(cameraState))")
        try await setPropUInt16Unlocked(.clientState, value: desiredClientState.rawValue)
        try await pollEventsUnlocked()

        if cameraState == .multipleTransfer {
            return
        }

        // Configure version property matching camera mode.
        if cameraState == .pcAutoSave {
            if let v = try await readOptionalUInt32PropUnlocked(.autoSaveVersion) {
                try await setPropUInt32Unlocked(.autoSaveVersion, value: v)
            }
        } else if desiredClientState == .viewAllImages {
            if let v = try await readOptionalUInt32PropUnlocked(.getObjectVersion) {
                log(String(format: "Echoing GetObjectVersion (0xDF22): 0x%X", v))
                try await setPropUInt32Unlocked(.getObjectVersion, value: v)
            }
        } else if remoteVersion != nil {
            try await setPropUInt32Unlocked(.remoteVersion, value: FujiConstants.cameraRemoteVersion)
            if cameraState == .remoteAccess {
                try await switchRemoteToImageGalleryUnlocked()
            }
        }

        try await pollEventsUnlocked()
    }

    private func switchRemoteToImageGalleryUnlocked() async throws {
        log("Switching remote-access camera into image gallery mode (0xDF01=11)...")
        _ = try? await pollEventsUnlocked()
        _ = try? await setPropUInt16Unlocked(.cameraState, value: UInt16(FujiCameraState.remoteAccess.rawValue))
        _ = try? await pollEventsUnlocked()
        _ = try? await pollEventsUnlocked()
        try await setPropUInt16Unlocked(.clientState, value: FujiClientState.remoteImageView.rawValue)
        _ = try? await pollEventsUnlocked()

        if let v = try await readOptionalUInt32PropUnlocked(.remoteGetObjectVersion) {
            remoteImageViewVersion = v
            _ = try? await setPropUInt32Unlocked(.remoteGetObjectVersion, value: 5)
        }
        _ = try? await pollEventsUnlocked()
    }

    @discardableResult
    private func pollEventsUnlocked() async throws -> [FujiEvent] {
        let resp = try await sendCommandUnlocked(
            .getDevicePropValue,
            params: [UInt32(FujiDevicePropCode.eventsList.rawValue)],
            allowCodes: [.ok, .devicePropNotSupported, .deviceBusy]
        )
        guard resp.responseCode == PTPResponseCode.ok.rawValue, !resp.data.isEmpty else {
            return []
        }

        let events = try FujiEvent.decodeList(from: resp.data)
        for ev in events {
            switch ev.code {
            case FujiDevicePropCode.cameraState.rawValue:
                cameraState = FujiCameraState(rawOrUnknown: ev.value)
            case FujiDevicePropCode.objectCount.rawValue:
                objectCount = Int(ev.value)
            default:
                break
            }
        }
        return events
    }

    private func fetchObjectHandlesFallbackUnlocked() async throws -> [UInt32] {
        let resp = try await sendCommandUnlocked(.getObjectHandles, params: [0xFFFF_FFFF, 0, 0])
        guard resp.data.count >= 4 else { return [] }
        var reader = BinaryReader(resp.data)
        let count = Int(try reader.readUInt32())
        var handles: [UInt32] = []
        handles.reserveCapacity(count)
        for _ in 0..<count {
            guard reader.remaining >= 4 else { break }
            handles.append(try reader.readUInt32())
        }
        return handles
    }

    private func readOptionalUInt32PropUnlocked(_ prop: FujiDevicePropCode) async throws -> UInt32? {
        let resp = try await sendCommandUnlocked(
            .getDevicePropValue,
            params: [UInt32(prop.rawValue)],
            allowCodes: [.ok, .devicePropNotSupported, .operationNotSupported, .parameterNotSupported, .generalError]
        )
        guard resp.responseCode == PTPResponseCode.ok.rawValue else {
            return nil
        }
        var reader = BinaryReader(resp.data)
        let parsed: UInt32
        if resp.data.count >= 4 {
            parsed = try reader.readUInt32()
        } else if resp.data.count >= 2 {
            parsed = UInt32(try reader.readUInt16())
        } else if resp.data.count >= 1 {
            parsed = UInt32(try reader.readUInt8())
        } else {
            return nil
        }
        return parsed == 0xFFFF_FFFF ? nil : parsed
    }

    private func setPropUInt16Unlocked(_ prop: FujiDevicePropCode, value: UInt16) async throws {
        var writer = BinaryWriter(capacity: 2)
        writer.writeUInt16(value)
        _ = try await sendCommandWithDataUnlocked(
            .setDevicePropValue,
            params: [UInt32(prop.rawValue)],
            data: writer.data
        )
    }

    private func setPropUInt32Unlocked(_ prop: FujiDevicePropCode, value: UInt32) async throws {
        var writer = BinaryWriter(capacity: 4)
        writer.writeUInt32(value)
        _ = try await sendCommandWithDataUnlocked(
            .setDevicePropValue,
            params: [UInt32(prop.rawValue)],
            data: writer.data
        )
    }

    private struct CommandResult {
        let responseCode: UInt16
        let data: Data
        let params: [UInt32]
    }

    private func sendCommandUnlocked(
        _ op: PTPOpCode,
        params: [UInt32],
        allowCodes: Set<PTPResponseCode> = [.ok]
    ) async throws -> CommandResult {
        guard let conn = transport else { throw FujiError.notConnected }
        let tx = nextTransactionID()
        let packet = PTPBulkPacket.command(op, transactionID: tx, params: params).encode()
        try await conn.send(packet)
        return try await receiveResponseUnlocked(for: op, allowCodes: allowCodes)
    }

    private func sendStreamingCommandUnlocked(
        _ op: PTPOpCode,
        params: [UInt32],
        allowCodes: Set<PTPResponseCode> = [.ok],
        onDataSlice: (Data) -> Void
    ) async throws -> CommandResult {
        guard let conn = transport else { throw FujiError.notConnected }
        let tx = nextTransactionID()
        let packet = PTPBulkPacket.command(op, transactionID: tx, params: params).encode()
        try await conn.send(packet)
        return try await receiveStreamingResponseUnlocked(
            for: op,
            allowCodes: allowCodes,
            onDataSlice: onDataSlice
        )
    }

    private func sendCommandWithDataUnlocked(
        _ op: PTPOpCode,
        params: [UInt32],
        data: Data,
        allowCodes: Set<PTPResponseCode> = [.ok]
    ) async throws -> CommandResult {
        guard let conn = transport else { throw FujiError.notConnected }
        let tx = nextTransactionID()
        let cmdBytes = PTPBulkPacket.command(op, transactionID: tx, params: params).encode()
        let dataBytes = PTPBulkPacket.dataPacket(op, transactionID: tx, data: data).encode()
        var combined = Data(capacity: cmdBytes.count + dataBytes.count)
        combined.append(cmdBytes)
        combined.append(dataBytes)
        try await conn.send(combined)
        return try await receiveResponseUnlocked(for: op, allowCodes: allowCodes)
    }

    private func receiveResponseUnlocked(
        for op: PTPOpCode,
        allowCodes: Set<PTPResponseCode>
    ) async throws -> CommandResult {
        var accumulatedData = Data()

        while true {
            let container = try await readNextBulkContainerUnlocked()
            switch container.type {
            case .data:
                accumulatedData.append(container.payload)
            case .response:
                let rc = container.code
                let allowedRaw = Set(allowCodes.map(\.rawValue))
                if !allowedRaw.contains(rc) {
                    throw FujiError.ptpError(op: op.rawValue, code: rc)
                }
                var respParams: [UInt32] = []
                var reader = BinaryReader(container.payload)
                while reader.remaining >= 4 {
                    respParams.append(try reader.readUInt32())
                }
                return CommandResult(responseCode: rc, data: accumulatedData, params: respParams)
            case .event:
                log(String(format: "Ignored unsolicited PTP event container 0x%04X", container.code))
            case .command:
                throw FujiError.invalidPacket("Unexpected inbound command container 0x\(String(container.code, radix: 16))")
            }
        }
    }

    private func receiveStreamingResponseUnlocked(
        for op: PTPOpCode,
        allowCodes: Set<PTPResponseCode>,
        onDataSlice: (Data) -> Void
    ) async throws -> CommandResult {
        guard let conn = transport else { throw FujiError.notConnected }
        let sliceSize = FujiConstants.streamReadSliceSize

        while true {
            let header = try await readNextBulkHeaderUnlocked()
            let payloadLength = Int(header.length) - 12

            switch header.type {
            case .data:
                var remaining = payloadLength
                while remaining > 0 {
                    if Task.isCancelled {
                        throw FujiError.cancelled
                    }
                    let toRead = min(remaining, sliceSize)
                    let slice = try await conn.receiveExact(toRead, timeoutSeconds: config.ioTimeoutSeconds)
                    if slice.isEmpty {
                        throw FujiError.connectionClosedByCamera
                    }
                    onDataSlice(slice)
                    remaining -= slice.count
                }
            case .response:
                let payload = payloadLength > 0
                    ? try await conn.receiveExact(payloadLength, timeoutSeconds: config.ioTimeoutSeconds)
                    : Data()
                let rc = header.code
                let allowedRaw = Set(allowCodes.map(\.rawValue))
                if !allowedRaw.contains(rc) {
                    throw FujiError.ptpError(op: op.rawValue, code: rc)
                }
                var respParams: [UInt32] = []
                var reader = BinaryReader(payload)
                while reader.remaining >= 4 {
                    respParams.append(try reader.readUInt32())
                }
                return CommandResult(responseCode: rc, data: Data(), params: respParams)
            case .event:
                if payloadLength > 0 {
                    _ = try await conn.receiveExact(payloadLength, timeoutSeconds: config.ioTimeoutSeconds)
                }
                log(String(format: "Ignored unsolicited PTP event container 0x%04X", header.code))
            case .command:
                throw FujiError.invalidPacket("Unexpected inbound command container 0x\(String(header.code, radix: 16))")
            }
        }
    }

    private func readNextBulkHeaderUnlocked() async throws -> (length: UInt32, type: PTPContainerType, code: UInt16, transactionID: UInt32) {
        guard let conn = transport else { throw FujiError.notConnected }

        // Read first 8 bytes first to detect Fujifilm's 8-byte goodbye packet [8, 0xffffffff].
        let first8 = try await conn.receiveExact(8, timeoutSeconds: config.ioTimeoutSeconds)
        if first8 == FujiConstants.goodbyePacket {
            throw FujiError.connectionClosedByCamera
        }

        let next4 = try await conn.receiveExact(4, timeoutSeconds: config.ioTimeoutSeconds)
        var header12 = Data(capacity: 12)
        header12.append(first8)
        header12.append(next4)

        return try PTPBulkPacket.decodeHeader(from: header12)
    }

    private func readNextBulkContainerUnlocked() async throws -> PTPBulkPacket {
        guard let conn = transport else { throw FujiError.notConnected }
        let header = try await readNextBulkHeaderUnlocked()
        let payloadLength = Int(header.length) - 12
        let payload: Data
        if payloadLength > 0 {
            payload = try await conn.receiveExact(payloadLength, timeoutSeconds: config.ioTimeoutSeconds)
        } else {
            payload = Data()
        }

        return PTPBulkPacket(
            type: header.type,
            code: header.code,
            transactionID: header.transactionID,
            payload: payload
        )
    }

    private func nextTransactionID() -> UInt32 {
        let current = transactionID
        transactionID &+= 1
        if transactionID == 0 { transactionID = 1 }
        return current
    }

    private func cleanupTransportUnlocked() async {
        let conn = transport
        transport = nil
        sessionInfo = nil
        await conn?.close()
    }

    private func log(_ message: String) {
        logHandler?(message)
    }
}
