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
/// All camera I/O is serialized through this actor so thumbnails, object queries, and full-res
/// downloads never interleave packets on the single command socket (TCP 55740).
public actor FujiClient {
    public typealias LogHandler = @Sendable (String) -> Void
    public typealias StatusHandler = @Sendable (String) -> Void
    public typealias ProgressHandler = @Sendable (TransferProgress) -> Void

    private let transportFactory: @Sendable () -> FujiByteTransport
    private var transport: FujiByteTransport?
    private var config: FujiClientConfiguration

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

    // MARK: - Connection & Session Setup

    /// Connects to the camera, runs the Fujifilm InitCommandRequest handshake, opens a PTP session,
    /// waits for the user to tap OK on the camera if prompted, and configures image browsing mode.
    public func connect(
        configuration: FujiClientConfiguration? = nil,
        onStatus: StatusHandler? = nil
    ) async throws -> FujiSessionInfo {
        if let updated = configuration {
            self.config = updated
        }

        if transport != nil {
            await disconnect()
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
                // Match libpict: brief retry in case the X100F TCP 55740 listener is still starting.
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
            let initResp = try await performHandshake(clientName: config.clientName)
            log("Connected to camera: \(initResp.cameraName) (len=\(initResp.length))")

            // Fujifilm cameras require >= 50ms between InitCommandAck and OpenSession.
            try await Task.sleep(nanoseconds: 50_000_000)

            // 2. OpenSession (Fujifilm starts OpenSession at transaction ID 1)
            sessionID = 1
            transactionID = 1
            onStatus?("Opening PTP session...")
            let openResp = try await sendCommand(.openSession, params: [sessionID], allowCodes: [.ok, .sessionAlreadyOpened])
            log(String(format: "OpenSession -> 0x%04X", openResp.responseCode))

            // 3. Poll initial events (0xD212) and wait if camera shows OK/Allow prompt.
            try await pollEvents()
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
                    try await pollEvents()
                }
            }
            log("Camera state: \(cameraState) (objects=\(objectCount))")

            // 4. Read optional remote version properties (0xDF25, 0xDF24)
            remoteImageViewVersion = try await readOptionalUInt32Prop(.remoteGetObjectVersion)
            remoteVersion = try await readOptionalUInt32Prop(.remoteVersion)
            if let rv = remoteVersion {
                log(String(format: "RemoteVersion (0xDF24): 0x%X", rv))
            }
            if let riv = remoteImageViewVersion {
                log(String(format: "RemoteGetObjectVersion (0xDF25): 0x%X", riv))
            }

            // 5. Negotiate ClientState (0xDF01) and version properties for gallery browsing.
            onStatus?("Configuring gallery mode...")
            try await configureGallerySession()

            // 6. Resolve object handles (1...N for Fujifilm Wi-Fi, with GetObjectHandles fallback).
            if objectCount > 0 {
                objectHandles = (1...UInt32(objectCount)).map { $0 }
            } else {
                objectHandles = (try? await fetchObjectHandlesFallback()) ?? []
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
            await cleanupTransport()
            throw error
        }
    }

    /// Gracefully closes the PTP session, sends Fujifilm's 8-byte goodbye packet, and closes TCP.
    public func disconnect() async {
        guard let conn = transport else { return }
        log("Disconnecting...")
        _ = try? await sendCommand(.closeSession, params: [], allowCodes: [.ok, .sessionNotOpen])
        _ = try? await conn.send(FujiConstants.goodbyePacket)
        await cleanupTransport()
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
        if enableExactSize {
            _ = try? await setPropUInt16(.enableCorrectFileSize, value: 1)
        }
        defer {
            if enableExactSize {
                // Best-effort reset handled explicitly by callers in download flow;
                // sync defer cannot await, so we reset below before returning.
            }
        }
        do {
            let result = try await sendCommand(.getObjectInfo, params: [handle])
            let info = try PTPObjectInfo.decode(handle: handle, from: result.data)
            if enableExactSize {
                _ = try? await setPropUInt16(.enableCorrectFileSize, value: 0)
            }
            return info
        } catch {
            if enableExactSize {
                _ = try? await setPropUInt16(.enableCorrectFileSize, value: 0)
            }
            throw error
        }
    }

    /// Fetches the embedded JPEG thumbnail for a photo handle.
    public func fetchThumbnail(handle: UInt32) async throws -> Data {
        // Newer Fujifilm cameras (> 0x20006) block on GetThumb unless GetObjectInfo is called first.
        if let rv = remoteVersion, rv > 0x0002_0006 {
            _ = try? await sendCommand(.getObjectInfo, params: [handle])
        }
        let result = try await sendCommand(.getThumb, params: [handle])
        guard result.data.count >= 100 else {
            throw FujiError.emptyPayload(handle: handle)
        }
        return result.data
    }

    /// Downloads a full-resolution photo via Fujifilm's `GetPartialObject` (`0x101B`) loop.
    /// Sets `0xD227 = 1` before `GetObjectInfo` so the camera reports the true full-res file size,
    /// streams in `chunkSize` (default 1 MiB) chunks, and resets `0xD227 = 0` afterward.
    public func downloadPhoto(
        handle: UInt32,
        chunkSize: UInt32? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> DownloadedPhoto {
        let effectiveChunk = max(65_536, chunkSize ?? config.chunkSize)

        try await pollEvents()
        _ = try? await setPropUInt16(.enableCorrectFileSize, value: 1)

        var didResetFlag = false
        func resetExactSizeFlag() async {
            guard !didResetFlag else { return }
            didResetFlag = true
            _ = try? await pollEvents()
            _ = try? await setPropUInt16(.enableCorrectFileSize, value: 0)
        }

        do {
            let infoResp = try await sendCommand(.getObjectInfo, params: [handle])
            let info = try PTPObjectInfo.decode(handle: handle, from: infoResp.data)

            if !info.isJPEG {
                _ = try? await setPropUInt16(.enableCorrectFileSize, value: 0)
            }

            let totalBytes = Int(info.compressedSize)
            guard totalBytes > 0 else {
                throw FujiError.emptyPayload(handle: handle)
            }

            var output = Data()
            output.reserveCapacity(totalBytes)

            let startTime = Date()
            var offset: UInt32 = 0

            while Int(offset) < totalBytes {
                if Task.isCancelled {
                    throw FujiError.cancelled
                }

                let remaining = UInt32(totalBytes) - offset
                let requestSize = min(remaining, effectiveChunk)

                let chunkResp = try await sendCommand(
                    .getPartialObject,
                    params: [handle, offset, requestSize]
                )

                if chunkResp.data.isEmpty {
                    throw FujiError.emptyPayload(handle: handle)
                }

                output.append(chunkResp.data)
                offset += UInt32(chunkResp.data.count)

                let elapsed = Date().timeIntervalSince(startTime)
                onProgress?(TransferProgress(
                    handle: handle,
                    filename: info.filename,
                    bytesReceived: output.count,
                    totalBytes: totalBytes,
                    elapsedSeconds: elapsed
                ))
            }

            let duration = Date().timeIntervalSince(startTime)
            log(String(
                format: "Downloaded %@ (%.2f MB in %.2fs = %.2f MB/s)",
                info.filename,
                Double(output.count) / 1_048_576.0,
                duration,
                duration > 0 ? (Double(output.count) / 1_048_576.0) / duration : 0
            ))

            await resetExactSizeFlag()
            return DownloadedPhoto(info: info, data: output, durationSeconds: duration)
        } catch {
            await resetExactSizeFlag()
            throw error
        }
    }

    // MARK: - Protocol Internals

    private func performHandshake(clientName: String) async throws -> FujiInitResponse {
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

    private func configureGallerySession() async throws {
        // Choose ClientState matching libfuji's fuji_config_init_mode()
        let desiredClientState: FujiClientState
        if remoteVersion != nil || cameraState == .remoteAccess {
            desiredClientState = .remoteMode
        } else if cameraState == .multipleTransfer {
            desiredClientState = .viewMultiple
        } else if cameraState == .pcAutoSave {
            desiredClientState = .oldRemote
        } else {
            desiredClientState = .viewAllImages
        }

        log("Setting ClientState (0xDF01) -> \(desiredClientState.rawValue)")
        try await setPropUInt16(.clientState, value: desiredClientState.rawValue)
        try await pollEvents()

        if cameraState == .multipleTransfer {
            return
        }

        // Configure version property
        if cameraState == .pcAutoSave {
            if let v = try await readOptionalUInt32Prop(.autoSaveVersion) {
                try await setPropUInt32(.autoSaveVersion, value: v)
            }
        } else if remoteVersion == nil {
            if let v = try await readOptionalUInt32Prop(.getObjectVersion) {
                log(String(format: "Echoing GetObjectVersion (0xDF22): 0x%X", v))
                try await setPropUInt32(.getObjectVersion, value: v)
            }
        } else {
            try await setPropUInt32(.remoteVersion, value: FujiConstants.cameraRemoteVersion)
            if cameraState == .remoteAccess {
                try await switchRemoteToImageGallery()
            }
        }

        try await pollEvents()
    }

    private func switchRemoteToImageGallery() async throws {
        log("Switching remote-access camera into image gallery mode (0xDF01=11)...")
        _ = try? await pollEvents()
        _ = try? await setPropUInt16(.cameraState, value: UInt16(FujiCameraState.remoteAccess.rawValue))
        _ = try? await pollEvents()
        _ = try? await pollEvents()
        try await setPropUInt16(.clientState, value: FujiClientState.remoteImageView.rawValue)
        _ = try? await pollEvents()

        if let v = try await readOptionalUInt32Prop(.remoteGetObjectVersion) {
            remoteImageViewVersion = v
            _ = try? await setPropUInt32(.remoteGetObjectVersion, value: 5)
        }
        _ = try? await pollEvents()
    }

    @discardableResult
    public func pollEvents() async throws -> [FujiEvent] {
        let resp = try await sendCommand(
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

    private func fetchObjectHandlesFallback() async throws -> [UInt32] {
        let resp = try await sendCommand(.getObjectHandles, params: [0xFFFF_FFFF, 0, 0])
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

    private func readOptionalUInt32Prop(_ prop: FujiDevicePropCode) async throws -> UInt32? {
        let resp = try await sendCommand(
            .getDevicePropValue,
            params: [UInt32(prop.rawValue)],
            allowCodes: [.ok, .devicePropNotSupported, .operationNotSupported, .parameterNotSupported, .generalError]
        )
        guard resp.responseCode == PTPResponseCode.ok.rawValue else {
            return nil
        }
        var reader = BinaryReader(resp.data)
        if resp.data.count >= 4 {
            return try reader.readUInt32()
        } else if resp.data.count >= 2 {
            return UInt32(try reader.readUInt16())
        } else if resp.data.count >= 1 {
            return UInt32(try reader.readUInt8())
        }
        return nil
    }

    private func setPropUInt16(_ prop: FujiDevicePropCode, value: UInt16) async throws {
        var writer = BinaryWriter(capacity: 2)
        writer.writeUInt16(value)
        _ = try await sendCommandWithData(
            .setDevicePropValue,
            params: [UInt32(prop.rawValue)],
            data: writer.data
        )
    }

    private func setPropUInt32(_ prop: FujiDevicePropCode, value: UInt32) async throws {
        var writer = BinaryWriter(capacity: 4)
        writer.writeUInt32(value)
        _ = try await sendCommandWithData(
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

    private func sendCommand(
        _ op: PTPOpCode,
        params: [UInt32],
        allowCodes: Set<PTPResponseCode> = [.ok]
    ) async throws -> CommandResult {
        guard let conn = transport else { throw FujiError.notConnected }
        let tx = nextTransactionID()
        let packet = PTPBulkPacket.command(op, transactionID: tx, params: params).encode()
        try await conn.send(packet)
        return try await receiveResponse(for: op, allowCodes: allowCodes)
    }

    private func sendCommandWithData(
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
        return try await receiveResponse(for: op, allowCodes: allowCodes)
    }

    private func receiveResponse(
        for op: PTPOpCode,
        allowCodes: Set<PTPResponseCode>
    ) async throws -> CommandResult {
        var accumulatedData = Data()

        while true {
            let container = try await readNextBulkContainer()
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

    private func readNextBulkContainer() async throws -> PTPBulkPacket {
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

        let header = try PTPBulkPacket.decodeHeader(from: header12)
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

    private func cleanupTransport() async {
        let conn = transport
        transport = nil
        sessionInfo = nil
        await conn?.close()
    }

    private func log(_ message: String) {
        logHandler?(message)
    }
}
