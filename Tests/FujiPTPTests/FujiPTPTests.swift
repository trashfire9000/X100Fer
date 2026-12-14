import XCTest
@testable import FujiPTP

/// Deterministic in-memory mock Fujifilm X100F camera implementing the exact PTP/IP-USB wire format.
final class MockX100FCameraTransport: FujiByteTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inboundQueue = Data()
    private var outboundBuffer = Data()
    private var handshakeDone = false
    private var eventPolls = 0
    private var exactSizeEnabled = false
    private var requireApprovalPolls: Int
    private let photos: [UInt32: (filename: String, jpeg: Data, thumb: Data)]
    private let maxResponseChunkBytes: Int?
    private let failChunkSizesAbove: UInt32?
    private(set) var receivedGoodbye = false
    private(set) var receivedOpenSession = false
    private(set) var receivedClientState: UInt16?
    private(set) var maxPartialRequestBytes: UInt32 = 0
    private(set) var partialRequestCount: Int = 0

    init(
        requireApprovalPolls: Int = 1,
        photos: [UInt32: (filename: String, jpeg: Data, thumb: Data)],
        maxResponseChunkBytes: Int? = nil,
        failChunkSizesAbove: UInt32? = nil
    ) {
        self.requireApprovalPolls = requireApprovalPolls
        self.photos = photos
        self.maxResponseChunkBytes = maxResponseChunkBytes
        self.failChunkSizesAbove = failChunkSizesAbove
    }

    func connect(host: String, port: UInt16, pinToWiFi: Bool, timeoutSeconds: Double) async throws {}

    func send(_ data: Data) async throws {
        lock.lock()
        defer { lock.unlock() }

        if data == FujiConstants.goodbyePacket {
            receivedGoodbye = true
            return
        }

        if !handshakeDone {
            XCTAssertEqual(data.count, 0x52, "Fujifilm InitCommandRequest must be exactly 82 (0x52) bytes")
            var reader = BinaryReader(data)
            let len = try reader.readUInt32()
            let type = try reader.readUInt32()
            let version = try reader.readUInt32()
            XCTAssertEqual(len, 0x52)
            XCTAssertEqual(type, PTPIPPacketType.initCommandRequest.rawValue)
            XCTAssertEqual(version, FujiConstants.protocolVersion)
            handshakeDone = true

            // Enqueue InitCommandAck with camera name "FUJIFILM X100F"
            var body = BinaryWriter()
            body.writeUInt32(PTPIPPacketType.initCommandAck.rawValue)
            body.writeUInt32(0x0000_0001)
            body.writeUInt32(0x1111_1111)
            body.writeUInt32(0x2222_2222)
            body.writeUInt32(0x3333_3333)
            body.writeUInt32(0x4444_4444)
            body.writeFixedUTF16LE("FUJIFILM X100F", byteLength: 32)

            var ack = BinaryWriter()
            ack.writeUInt32(UInt32(4 + body.data.count))
            ack.writeBytes(body.data)
            inboundQueue.append(ack.data)
            return
        }

        outboundBuffer.append(data)
        try processOutboundContainersLocked()
    }

    func receiveExact(_ byteCount: Int, timeoutSeconds: Double) async throws -> Data {
        // Yield once to simulate real socket latency and expose any actor-reentrancy interleaving bugs.
        await Task.yield()
        lock.lock()
        defer { lock.unlock() }
        guard inboundQueue.count >= byteCount else {
            throw FujiError.connectionClosedByCamera
        }
        let start = inboundQueue.startIndex
        let slice = Data(inboundQueue[start..<(start + byteCount)])
        inboundQueue.removeSubrange(start..<(start + byteCount))
        return slice
    }

    func close() async {}

    // MARK: - Mock Camera State Machine

    private var pendingSetProp: (code: UInt16, tx: UInt32)?

    private func processOutboundContainersLocked() throws {
        while outboundBuffer.count >= 12 {
            let header12 = Data(outboundBuffer.prefix(12))
            let hdr = try PTPBulkPacket.decodeHeader(from: header12)
            guard outboundBuffer.count >= Int(hdr.length) else { return }

            let full = Data(outboundBuffer.prefix(Int(hdr.length)))
            outboundBuffer.removeFirst(Int(hdr.length))
            let payload = Data(full.dropFirst(12))

            if hdr.type == .command {
                var r = BinaryReader(payload)
                var params: [UInt32] = []
                while r.remaining >= 4 {
                    params.append(try r.readUInt32())
                }
                handleCommandLocked(code: hdr.code, tx: hdr.transactionID, params: params)
            } else if hdr.type == .data {
                if let pending = pendingSetProp {
                    pendingSetProp = nil
                    handleSetPropDataLocked(propCode: pending.code, tx: pending.tx, data: payload)
                }
            }
        }
    }

    private func handleCommandLocked(code: UInt16, tx: UInt32, params: [UInt32]) {
        switch code {
        case PTPOpCode.openSession.rawValue:
            receivedOpenSession = true
            XCTAssertEqual(tx, 1, "Fujifilm OpenSession must use transaction ID 1")
            enqueueResponseLocked(code: PTPResponseCode.ok.rawValue, tx: tx)

        case PTPOpCode.closeSession.rawValue:
            enqueueResponseLocked(code: PTPResponseCode.ok.rawValue, tx: tx)

        case PTPOpCode.getDevicePropValue.rawValue:
            let prop = params.first.map { UInt16($0 & 0xFFFF) } ?? 0
            switch prop {
            case FujiDevicePropCode.eventsList.rawValue:
                eventPolls += 1
                var ev = BinaryWriter()
                if eventPolls <= requireApprovalPolls {
                    ev.writeUInt16(1)
                    ev.writeUInt16(FujiDevicePropCode.cameraState.rawValue)
                    ev.writeUInt32(FujiCameraState.waitForAccess.rawValue)
                } else {
                    ev.writeUInt16(2)
                    ev.writeUInt16(FujiDevicePropCode.cameraState.rawValue)
                    ev.writeUInt32(FujiCameraState.fullAccess.rawValue)
                    ev.writeUInt16(FujiDevicePropCode.objectCount.rawValue)
                    ev.writeUInt32(UInt32(photos.count))
                }
                enqueueDataAndOKLocked(op: code, tx: tx, payload: ev.data)

            case FujiDevicePropCode.getObjectVersion.rawValue:
                var w = BinaryWriter()
                w.writeUInt32(0x0002_0004)
                enqueueDataAndOKLocked(op: code, tx: tx, payload: w.data)

            case FujiDevicePropCode.remoteVersion.rawValue,
                 FujiDevicePropCode.remoteGetObjectVersion.rawValue:
                enqueueResponseLocked(code: PTPResponseCode.devicePropNotSupported.rawValue, tx: tx)

            default:
                enqueueResponseLocked(code: PTPResponseCode.devicePropNotSupported.rawValue, tx: tx)
            }

        case PTPOpCode.setDevicePropValue.rawValue:
            let prop = params.first.map { UInt16($0 & 0xFFFF) } ?? 0
            pendingSetProp = (prop, tx)

        case PTPOpCode.getObjectInfo.rawValue:
            let handle = params.first ?? 0
            guard let photo = photos[handle] else {
                enqueueResponseLocked(code: PTPResponseCode.invalidObjectHandle.rawValue, tx: tx)
                return
            }
            let reportedSize: UInt32 = exactSizeEnabled ? UInt32(photo.jpeg.count) : 102_400
            let infoData = makeObjectInfoPayload(
                filename: photo.filename,
                compressedSize: reportedSize,
                width: 6000,
                height: 4000
            )
            enqueueDataAndOKLocked(op: code, tx: tx, payload: infoData)

        case PTPOpCode.getThumb.rawValue:
            let handle = params.first ?? 0
            guard let photo = photos[handle] else {
                enqueueResponseLocked(code: PTPResponseCode.invalidObjectHandle.rawValue, tx: tx)
                return
            }
            enqueueDataAndOKLocked(op: code, tx: tx, payload: photo.thumb)

        case PTPOpCode.getPartialObject.rawValue:
            let handle = params[0]
            let offset = Int(params[1])
            let requested = Int(params[2])
            partialRequestCount += 1
            maxPartialRequestBytes = max(maxPartialRequestBytes, params[2])
            if let limit = failChunkSizesAbove, params[2] > limit {
                enqueueResponseLocked(code: PTPResponseCode.parameterNotSupported.rawValue, tx: tx)
                return
            }
            guard let photo = photos[handle], offset < photo.jpeg.count else {
                enqueueResponseLocked(code: PTPResponseCode.invalidObjectHandle.rawValue, tx: tx)
                return
            }
            let effectiveReply = maxResponseChunkBytes.map { min(requested, $0) } ?? requested
            let end = min(photo.jpeg.count, offset + effectiveReply)
            let chunk = Data(photo.jpeg[offset..<end])
            enqueueDataAndOKLocked(op: code, tx: tx, payload: chunk)

        default:
            enqueueResponseLocked(code: PTPResponseCode.operationNotSupported.rawValue, tx: tx)
        }
    }

    private func handleSetPropDataLocked(propCode: UInt16, tx: UInt32, data: Data) {
        var reader = BinaryReader(data)
        if propCode == FujiDevicePropCode.clientState.rawValue, let val = try? reader.readUInt16() {
            receivedClientState = val
        } else if propCode == FujiDevicePropCode.enableCorrectFileSize.rawValue, let val = try? reader.readUInt16() {
            exactSizeEnabled = (val != 0)
        }
        enqueueResponseLocked(code: PTPResponseCode.ok.rawValue, tx: tx)
    }

    private func enqueueDataAndOKLocked(op: UInt16, tx: UInt32, payload: Data) {
        let dataPkt = PTPBulkPacket(type: .data, code: op, transactionID: tx, payload: payload).encode()
        inboundQueue.append(dataPkt)
        enqueueResponseLocked(code: PTPResponseCode.ok.rawValue, tx: tx)
    }

    private func enqueueResponseLocked(code: UInt16, tx: UInt32) {
        let resp = PTPBulkPacket(type: .response, code: code, transactionID: tx).encode()
        inboundQueue.append(resp)
    }

    private func makeObjectInfoPayload(filename: String, compressedSize: UInt32, width: UInt32, height: UInt32) -> Data {
        var w = BinaryWriter(capacity: 128)
        w.writeUInt32(0x1000_0001) // storage_id
        w.writeUInt16(PTPObjectFormat.exifJPEG.rawValue)
        w.writeUInt16(0) // protection
        w.writeUInt32(compressedSize)
        w.writeUInt16(PTPObjectFormat.exifJPEG.rawValue) // thumb_format
        w.writeUInt32(4096) // thumb_size
        w.writeUInt32(160) // thumb_w
        w.writeUInt32(120) // thumb_h
        w.writeUInt32(width)
        w.writeUInt32(height)
        w.writeUInt32(24) // bit depth
        w.writeUInt32(0) // parent
        w.writeUInt16(0) // assoc_type
        w.writeUInt32(0) // assoc_desc
        w.writeUInt32(0) // seq
        writePTPString(&w, filename)
        writePTPString(&w, "20261212T120000")
        writePTPString(&w, "")
        writePTPString(&w, "")
        return w.data
    }

    private func writePTPString(_ w: inout BinaryWriter, _ s: String) {
        if s.isEmpty {
            w.writeUInt8(0)
            return
        }
        let units = Array(s.utf16)
        w.writeUInt8(UInt8(units.count + 1))
        for u in units {
            w.writeUInt16(u)
        }
        w.writeUInt16(0)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TransferProgress] = []

    func record(_ progress: TransferProgress) {
        lock.lock()
        items.append(progress)
        lock.unlock()
    }

    var values: [TransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

final class FujiPTPTests: XCTestCase {
    func testInitRequestExactWireFormat() throws {
        let req = FujiInitRequest(clientName: "X100Fer")
        let encoded = req.encode()
        XCTAssertEqual(encoded.count, 0x52)

        var reader = BinaryReader(encoded)
        XCTAssertEqual(try reader.readUInt32(), 0x52)
        XCTAssertEqual(try reader.readUInt32(), 1)
        XCTAssertEqual(try reader.readUInt32(), 0x8F53_E4F2)
        XCTAssertEqual(try reader.readUInt32(), 0x5D48_A5AD)
        XCTAssertEqual(try reader.readUInt32(), 0x0B7F_B287)
        XCTAssertEqual(try reader.readUInt32(), 0xD0DE_D5D3)
        XCTAssertEqual(try reader.readUInt32(), 0x0000_0000)
        XCTAssertEqual(reader.readNullTerminatedUTF16LE(), "X100Fer")
    }

    func testEventListDecoding() throws {
        var w = BinaryWriter()
        w.writeUInt16(2)
        w.writeUInt16(FujiDevicePropCode.cameraState.rawValue)
        w.writeUInt32(FujiCameraState.fullAccess.rawValue)
        w.writeUInt16(FujiDevicePropCode.objectCount.rawValue)
        w.writeUInt32(42)

        let events = try FujiEvent.decodeList(from: w.data)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0], FujiEvent(code: 0xDF00, value: 2))
        XCTAssertEqual(events[1], FujiEvent(code: 0xD222, value: 42))
    }

    func testInitFailReasonDecoding() {
        var w = BinaryWriter()
        w.writeUInt32(12)
        w.writeUInt32(PTPIPPacketType.initFail.rawValue)
        w.writeUInt32(0x2019)

        XCTAssertThrowsError(try FujiInitResponse.decode(from: w.data)) { error in
            XCTAssertEqual(error as? FujiError, .handshakeRejected(type: 5, reason: 0x2019))
        }
    }

    func testEndToEndMockX100FSessionAndChunkedDownload() async throws {
        // 2.3 MiB synthetic JPEG to verify multi-chunk GetPartialObject reassembly (3 chunks at 1 MiB)
        var bigJPEG = Data([0xFF, 0xD8, 0xFF, 0xE1])
        bigJPEG.append(Data((0..<(2_400_000)).map { UInt8($0 & 0xFF) }))
        bigJPEG.append(Data([0xFF, 0xD9]))

        var fakeThumb = Data([0xFF, 0xD8])
        fakeThumb.append(Data(repeating: 0xAA, count: 512))
        fakeThumb.append(Data([0xFF, 0xD9]))

        let mock = MockX100FCameraTransport(
            requireApprovalPolls: 1,
            photos: [
                1: ("DSCF0001.JPG", bigJPEG, fakeThumb),
                2: ("DSCF0002.JPG", bigJPEG, fakeThumb),
            ]
        )

        let client = FujiClient(
            configuration: FujiClientConfiguration(pinToWiFi: false, chunkSize: 0x10_0000),
            transportFactory: { mock }
        )

        let session = try await client.connect()
        XCTAssertEqual(session.cameraName, "FUJIFILM X100F")
        XCTAssertEqual(session.cameraState, .fullAccess)
        XCTAssertEqual(session.objectCount, 2)
        XCTAssertTrue(mock.receivedOpenSession)
        XCTAssertEqual(mock.receivedClientState, FujiClientState.viewAllImages.rawValue)

        let handles = await client.handles(newestFirst: true)
        XCTAssertEqual(handles, [2, 1])

        // Gallery ObjectInfo with exactSize=false should return the dummy 100 KB size (fast path)
        let fastInfo = try await client.fetchObjectInfo(handle: 2, enableExactSize: false)
        XCTAssertEqual(fastInfo.filename, "DSCF0002.JPG")
        XCTAssertEqual(fastInfo.compressedSize, 102_400)

        // Thumbnail fetch
        let thumb = try await client.fetchThumbnail(handle: 2)
        XCTAssertEqual(thumb, fakeThumb)

        // Full download should flip 0xD227=1, fetch true 2.4MB size, and download in 1MiB chunks
        // while streaming progress every 128 KiB slice.
        let recorder = ProgressRecorder()
        let photo = try await client.downloadPhoto(handle: 2) { progress in
            recorder.record(progress)
        }
        let progressUpdates = recorder.values
        XCTAssertEqual(photo.info.filename, "DSCF0002.JPG")
        XCTAssertEqual(photo.data.count, bigJPEG.count)
        XCTAssertEqual(photo.data, bigJPEG)
        XCTAssertEqual(photo.chunkRequests, 3)
        XCTAssertEqual(mock.partialRequestCount, 3)
        XCTAssertGreaterThanOrEqual(progressUpdates.count, 18)
        XCTAssertEqual(progressUpdates.last?.fractionCompleted, 1.0)
        XCTAssertEqual(mock.maxPartialRequestBytes, 0x10_0000)

        // After download, 0xD227 must be back to 0 so gallery stays fast
        let infoAfter = try await client.fetchObjectInfo(handle: 1, enableExactSize: false)
        XCTAssertEqual(infoAfter.compressedSize, 102_400)

        await client.disconnect()
        XCTAssertTrue(mock.receivedGoodbye)
    }

    func testConcurrentThumbnailFetchesNeverInterleave() async throws {
        var photos: [UInt32: (filename: String, jpeg: Data, thumb: Data)] = [:]
        for h in UInt32(1)...20 {
            var thumb = Data([0xFF, 0xD8, UInt8(h)])
            thumb.append(Data(repeating: UInt8(h & 0xFF), count: 512))
            thumb.append(Data([0xFF, 0xD9]))
            photos[h] = (String(format: "DSCF%04u.JPG", h), thumb, thumb)
        }

        let mock = MockX100FCameraTransport(requireApprovalPolls: 0, photos: photos)
        let client = FujiClient(
            configuration: FujiClientConfiguration(pinToWiFi: false),
            transportFactory: { mock }
        )

        _ = try await client.connect()

        // Launch all 20 thumbnail fetches concurrently (just like LazyVGrid onAppear)
        try await withThrowingTaskGroup(of: (UInt32, Data).self) { group in
            for h in UInt32(1)...20 {
                group.addTask {
                    let data = try await client.fetchThumbnail(handle: h)
                    return (h, data)
                }
            }
            var received: [UInt32: Data] = [:]
            for try await (h, data) in group {
                received[h] = data
            }
            XCTAssertEqual(received.count, 20)
            for h in UInt32(1)...20 {
                XCTAssertEqual(received[h], photos[h]?.thumb, "Corrupted thumbnail for handle #\(h)")
            }
        }

        await client.disconnect()
    }

    func testDefault16MiBStreamingSingleRequestDownload() async throws {
        // 3.5 MiB synthetic JPEG should download in ONE GetPartialObject request with default 16 MiB chunk,
        // while still emitting frequent 128 KiB streaming progress updates.
        var bigJPEG = Data([0xFF, 0xD8, 0xFF, 0xE1])
        bigJPEG.append(Data((0..<(3_670_000)).map { UInt8(($0 * 7) & 0xFF) }))
        bigJPEG.append(Data([0xFF, 0xD9]))

        let mock = MockX100FCameraTransport(
            requireApprovalPolls: 0,
            photos: [1: ("DSCF0100.JPG", bigJPEG, Data([0xFF, 0xD8, 0xFF, 0xD9]))]
        )
        let client = FujiClient(
            configuration: FujiClientConfiguration(pinToWiFi: false),
            transportFactory: { mock }
        )

        _ = try await client.connect()
        let recorder = ProgressRecorder()
        let photo = try await client.downloadPhoto(handle: 1) { progress in
            recorder.record(progress)
        }

        XCTAssertEqual(photo.data, bigJPEG)
        XCTAssertEqual(photo.chunkRequests, 1)
        XCTAssertEqual(mock.partialRequestCount, 1)
        XCTAssertEqual(mock.maxPartialRequestBytes, UInt32(bigJPEG.count))
        XCTAssertGreaterThanOrEqual(recorder.values.count, 28)
        XCTAssertEqual(recorder.values.last?.bytesReceived, bigJPEG.count)
        await client.disconnect()
    }

    func testShortCameraRepliesAdvanceByActualBytesReturned() async throws {
        // Client asks for up to 16 MiB, camera caps each reply to 512 KiB.
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1])
        jpeg.append(Data((0..<(1_800_000)).map { UInt8(($0 ^ 0x5A) & 0xFF) }))
        jpeg.append(Data([0xFF, 0xD9]))

        let mock = MockX100FCameraTransport(
            requireApprovalPolls: 0,
            photos: [1: ("DSCF0101.JPG", jpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))],
            maxResponseChunkBytes: 512 * 1024
        )
        let client = FujiClient(
            configuration: FujiClientConfiguration(pinToWiFi: false),
            transportFactory: { mock }
        )

        _ = try await client.connect()
        let photo = try await client.downloadPhoto(handle: 1)

        XCTAssertEqual(photo.data, jpeg)
        XCTAssertEqual(photo.chunkRequests, 4) // 1.8 MB / 512 KiB = 4 replies
        await client.disconnect()
    }

    func testLargeChunkRejectionFallsBackTo1MiB() async throws {
        // Camera rejects GetPartialObject requests larger than 1 MiB with 0x2006.
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1])
        jpeg.append(Data((0..<(2_200_000)).map { UInt8(($0 + 13) & 0xFF) }))
        jpeg.append(Data([0xFF, 0xD9]))

        let mock = MockX100FCameraTransport(
            requireApprovalPolls: 0,
            photos: [1: ("DSCF0102.JPG", jpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))],
            failChunkSizesAbove: FujiConstants.fallbackChunkSize
        )
        let client = FujiClient(
            configuration: FujiClientConfiguration(pinToWiFi: false),
            transportFactory: { mock }
        )

        _ = try await client.connect()
        let photo = try await client.downloadPhoto(handle: 1)

        XCTAssertEqual(photo.data, jpeg)
        // 1 failed 2.2 MB request + 3 succeeded 1 MiB requests = 4 total requests
        XCTAssertEqual(mock.partialRequestCount, 4)
        await client.disconnect()
    }
}
