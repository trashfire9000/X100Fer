import Foundation

/// Constants, packet models, and errors for Fujifilm's proprietary PTP/IP-USB dialect
/// used by the X100F and other X-Processor Pro / EXR II Fujifilm cameras.
public enum FujiConstants {
    public static let defaultHost = "192.168.0.1"
    public static let commandPort: UInt16 = 55740
    public static let eventPort: UInt16 = 55741
    public static let liveViewPort: UInt16 = 55742

    /// Magic protocol version word sent in Fujifilm InitCommandRequest (little-endian).
    public static let protocolVersion: UInt32 = 0x8F53_E4F2

    /// Large partial-object chunk size (16 MiB) to minimize PTP stop-and-wait round-trips.
    /// X100F firmware (`network_ptp_partial_object.c`) clamps to remaining object size and streams
    /// one DATA container continuously; client falls back to `fallbackChunkSize` if rejected.
    public static let defaultChunkSize: UInt32 = 16 * 1024 * 1024

    /// Fallback partial-object chunk size (1 MiB) if a camera rejects larger requests.
    public static let fallbackChunkSize: UInt32 = 0x10_0000

    /// Streaming socket read slice (128 KiB) for smooth live progress, low memory overhead,
    /// and per-slice idle timeout reset during large DATA containers.
    public static let streamReadSliceSize: Int = 131_072

    /// Highest legacy Camera Remote protocol version negotiated via 0xDF24.
    public static let cameraRemoteVersion: UInt32 = 0x0002_000C

    /// 8-byte termination packet sent by Fujifilm cameras/clients on disconnect.
    public static let goodbyePacket = Data([0x08, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF])
}

public enum PTPIPPacketType: UInt32, Sendable {
    case initCommandRequest = 0x0000_0001
    case initCommandAck = 0x0000_0002
    case initEventRequest = 0x0000_0003
    case initEventAck = 0x0000_0004
    case initFail = 0x0000_0005
}

public enum PTPContainerType: UInt16, Sendable {
    case command = 0x0001
    case data = 0x0002
    case response = 0x0003
    case event = 0x0004
}

public enum PTPOpCode: UInt16, Sendable {
    case getDeviceInfo = 0x1001
    case openSession = 0x1002
    case closeSession = 0x1003
    case getStorageIDs = 0x1004
    case getStorageInfo = 0x1005
    case getNumObjects = 0x1006
    case getObjectHandles = 0x1007
    case getObjectInfo = 0x1008
    case getObject = 0x1009
    case getThumb = 0x100A
    case getDevicePropValue = 0x1015
    case setDevicePropValue = 0x1016
    case getPartialObject = 0x101B
    case initiateOpenCapture = 0x101C
    case terminateOpenCapture = 0x1018
    case fujiGetPropertyDescriptors = 0x902B
}

public enum PTPResponseCode: UInt16, Sendable {
    case ok = 0x2001
    case generalError = 0x2002
    case sessionNotOpen = 0x2003
    case invalidTransactionID = 0x2004
    case operationNotSupported = 0x2005
    case parameterNotSupported = 0x2006
    case incompleteTransfer = 0x2007
    case invalidStorageID = 0x2008
    case invalidObjectHandle = 0x2009
    case devicePropNotSupported = 0x200A
    case deviceBusy = 0x2019
    case sessionAlreadyOpened = 0x201E
    case accessDenied = 0x200F
}

public enum FujiDevicePropCode: UInt16, Sendable {
    case eventsList = 0xD212
    case selectedImagesMode = 0xD220
    case objectCount = 0xD222
    case compressSmall = 0xD226
    /// When 0, GetObjectInfo reports a dummy ~100 KB size (fast gallery/thumbnails).
    /// Set to 1 right before GetObjectInfo + GetPartialObject to get the true JPEG size.
    case enableCorrectFileSize = 0xD227
    case storageID = 0xD244
    case cameraState = 0xDF00
    case clientState = 0xDF01
    case imageGetVersion = 0xDF21
    case getObjectVersion = 0xDF22
    case autoSaveVersion = 0xDF23
    case remoteVersion = 0xDF24
    case remoteGetObjectVersion = 0xDF25
}

public enum FujiCameraState: UInt32, CustomStringConvertible, Sendable {
    case waitForAccess = 0
    case multipleTransfer = 1
    case fullAccess = 2
    case pcAutoSave = 3
    case remoteAccess = 6
    case remoteImageView = 11
    case unknown = 0xFFFF_FFFF

    public init(rawOrUnknown raw: UInt32) {
        self = FujiCameraState(rawValue: raw) ?? .unknown
    }

    public var description: String {
        switch self {
        case .waitForAccess: return "Waiting for OK on camera"
        case .multipleTransfer: return "Send Selected Images"
        case .fullAccess: return "Browse Camera (Full Access)"
        case .pcAutoSave: return "PC AutoSave"
        case .remoteAccess: return "Remote Access"
        case .remoteImageView: return "Remote Image Gallery"
        case .unknown: return "Unknown"
        }
    }
}

public enum FujiClientState: UInt16, Sendable {
    case viewMultiple = 1
    case viewAllImages = 2
    case oldRemote = 3
    case remoteMode = 5
    case cameraError = 7
    case remoteImageView = 11
}

public enum PTPObjectFormat: UInt16, Sendable {
    case exifJPEG = 0x3801
    case fujiRAW = 0xB103
    case quickTimeMOV = 0x300D
    case mp4 = 0xB982

    public var displayExtension: String {
        switch self {
        case .exifJPEG: return "JPG"
        case .fujiRAW: return "RAF"
        case .quickTimeMOV: return "MOV"
        case .mp4: return "MP4"
        }
    }
}

/// 82-byte (0x52) Fujifilm InitCommandRequest packet.
public struct FujiInitRequest: Sendable, Equatable {
    public let clientName: String
    public let guid: (UInt32, UInt32, UInt32, UInt32)

    public init(
        clientName: String = "X100Fer",
        guid: (UInt32, UInt32, UInt32, UInt32) = (0x5D48_A5AD, 0x0B7F_B287, 0xD0DE_D5D3, 0x0000_0000)
    ) {
        self.clientName = clientName
        self.guid = guid
    }

    public static func == (lhs: FujiInitRequest, rhs: FujiInitRequest) -> Bool {
        lhs.clientName == rhs.clientName &&
            lhs.guid.0 == rhs.guid.0 &&
            lhs.guid.1 == rhs.guid.1 &&
            lhs.guid.2 == rhs.guid.2 &&
            lhs.guid.3 == rhs.guid.3
    }

    public func encode() -> Data {
        var writer = BinaryWriter(capacity: 0x52)
        writer.writeUInt32(0x52)
        writer.writeUInt32(PTPIPPacketType.initCommandRequest.rawValue)
        writer.writeUInt32(FujiConstants.protocolVersion)
        writer.writeUInt32(guid.0)
        writer.writeUInt32(guid.1)
        writer.writeUInt32(guid.2)
        writer.writeUInt32(guid.3)
        writer.writeFixedUTF16LE(clientName, byteLength: 54)
        return writer.data
    }
}

public struct FujiInitResponse: Sendable, Equatable {
    public let length: UInt32
    public let type: UInt32
    public let sessionHint: UInt32
    public let cameraName: String

    public static func decode(from data: Data) throws -> FujiInitResponse {
        var reader = BinaryReader(data)
        let length = try reader.readUInt32()
        let type = try reader.readUInt32()
        if type != PTPIPPacketType.initCommandAck.rawValue {
            let reason: UInt32? = reader.remaining >= 4 ? (try? reader.readUInt32()) : nil
            throw FujiError.handshakeRejected(type: type, reason: reason)
        }
        let sessionHint = try reader.readUInt32()
        // Skip 16-byte GUID / reserved words (x1..x4)
        _ = try reader.readBytes(16)
        let cameraName = reader.readNullTerminatedUTF16LE()
        return FujiInitResponse(
            length: length,
            type: type,
            sessionHint: sessionHint,
            cameraName: cameraName.isEmpty ? "Fujifilm Camera" : cameraName
        )
    }
}

/// 12-byte USB-style PTP bulk container sent over TCP in Fujifilm's PTP_IP_USB protocol.
public struct PTPBulkPacket: Sendable, Equatable {
    public let type: PTPContainerType
    public let code: UInt16
    public let transactionID: UInt32
    public let payload: Data

    public init(type: PTPContainerType, code: UInt16, transactionID: UInt32, payload: Data = Data()) {
        self.type = type
        self.code = code
        self.transactionID = transactionID
        self.payload = payload
    }

    public static func command(
        _ op: PTPOpCode,
        transactionID: UInt32,
        params: [UInt32] = []
    ) -> PTPBulkPacket {
        var paramWriter = BinaryWriter(capacity: params.count * 4)
        for p in params {
            paramWriter.writeUInt32(p)
        }
        return PTPBulkPacket(
            type: .command,
            code: op.rawValue,
            transactionID: transactionID,
            payload: paramWriter.data
        )
    }

    public static func dataPacket(
        _ op: PTPOpCode,
        transactionID: UInt32,
        data: Data
    ) -> PTPBulkPacket {
        PTPBulkPacket(
            type: .data,
            code: op.rawValue,
            transactionID: transactionID,
            payload: data
        )
    }

    public func encode() -> Data {
        let totalLength = UInt32(12 + payload.count)
        var writer = BinaryWriter(capacity: Int(totalLength))
        writer.writeUInt32(totalLength)
        writer.writeUInt16(type.rawValue)
        writer.writeUInt16(code)
        writer.writeUInt32(transactionID)
        writer.writeBytes(payload)
        return writer.data
    }

    public static func decodeHeader(from header12: Data) throws -> (length: UInt32, type: PTPContainerType, code: UInt16, transactionID: UInt32) {
        var reader = BinaryReader(header12)
        let length = try reader.readUInt32()
        let rawType = try reader.readUInt16()
        let code = try reader.readUInt16()
        let tx = try reader.readUInt32()
        guard let containerType = PTPContainerType(rawValue: rawType) else {
            throw FujiError.invalidPacket("Unknown PTP container type 0x\(String(rawType, radix: 16))")
        }
        guard length >= 12 else {
            throw FujiError.invalidPacket("Invalid PTP container length \(length)")
        }
        return (length, containerType, code, tx)
    }
}

public struct FujiEvent: Sendable, Equatable {
    public let code: UInt16
    public let value: UInt32

    public static func decodeList(from data: Data) throws -> [FujiEvent] {
        guard data.count >= 2 else { return [] }
        var reader = BinaryReader(data)
        let count = Int(try reader.readUInt16())
        var events: [FujiEvent] = []
        events.reserveCapacity(count)
        for _ in 0..<count {
            guard reader.remaining >= 6 else { break }
            let code = try reader.readUInt16()
            let value = try reader.readUInt32()
            events.append(FujiEvent(code: code, value: value))
        }
        return events
    }
}

public struct PTPObjectInfo: Sendable, Equatable, Identifiable {
    public let handle: UInt32
    public let storageID: UInt32
    public let objectFormat: UInt16
    public let protectionStatus: UInt16
    public let compressedSize: UInt32
    public let thumbFormat: UInt16
    public let thumbCompressedSize: UInt32
    public let thumbWidth: UInt32
    public let thumbHeight: UInt32
    public let imageWidth: UInt32
    public let imageHeight: UInt32
    public let imageBitDepth: UInt32
    public let parentObject: UInt32
    public let associationType: UInt16
    public let associationDesc: UInt32
    public let sequenceNumber: UInt32
    public let filename: String
    public let captureDate: String
    public let modificationDate: String
    public let keywords: String

    public var id: UInt32 { handle }

    public var isJPEG: Bool {
        objectFormat == PTPObjectFormat.exifJPEG.rawValue
    }

    public static func decode(handle: UInt32, from data: Data) throws -> PTPObjectInfo {
        var reader = BinaryReader(data)
        let storageID = try reader.readUInt32()
        let objectFormat = try reader.readUInt16()
        let protectionStatus = try reader.readUInt16()
        let compressedSize = try reader.readUInt32()
        let thumbFormat = try reader.readUInt16()
        let thumbCompressedSize = try reader.readUInt32()
        let thumbWidth = try reader.readUInt32()
        let thumbHeight = try reader.readUInt32()
        let imageWidth = try reader.readUInt32()
        let imageHeight = try reader.readUInt32()
        let imageBitDepth = try reader.readUInt32()
        let parentObject = try reader.readUInt32()
        let associationType = try reader.readUInt16()
        let associationDesc = try reader.readUInt32()
        let sequenceNumber = try reader.readUInt32()

        let filename = reader.remaining > 0 ? (try? reader.readPTPString()) ?? "" : ""
        let captureDate = reader.remaining > 0 ? (try? reader.readPTPString()) ?? "" : ""
        let modificationDate = reader.remaining > 0 ? (try? reader.readPTPString()) ?? "" : ""
        let keywords = reader.remaining > 0 ? (try? reader.readPTPString()) ?? "" : ""

        return PTPObjectInfo(
            handle: handle,
            storageID: storageID,
            objectFormat: objectFormat,
            protectionStatus: protectionStatus,
            compressedSize: compressedSize,
            thumbFormat: thumbFormat,
            thumbCompressedSize: thumbCompressedSize,
            thumbWidth: thumbWidth,
            thumbHeight: thumbHeight,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            imageBitDepth: imageBitDepth,
            parentObject: parentObject,
            associationType: associationType,
            associationDesc: associationDesc,
            sequenceNumber: sequenceNumber,
            filename: filename.isEmpty ? String(format: "DSCF%04u.JPG", handle) : filename,
            captureDate: captureDate,
            modificationDate: modificationDate,
            keywords: keywords
        )
    }
}

public struct FujiSessionInfo: Sendable, Equatable {
    public let cameraName: String
    public let cameraState: FujiCameraState
    public let objectCount: Int
    public let remoteVersion: UInt32?
    public let remoteImageViewVersion: UInt32?

    public init(
        cameraName: String,
        cameraState: FujiCameraState,
        objectCount: Int,
        remoteVersion: UInt32?,
        remoteImageViewVersion: UInt32?
    ) {
        self.cameraName = cameraName
        self.cameraState = cameraState
        self.objectCount = objectCount
        self.remoteVersion = remoteVersion
        self.remoteImageViewVersion = remoteImageViewVersion
    }
}

public struct TransferProgress: Sendable, Equatable {
    public let handle: UInt32
    public let filename: String
    public let bytesReceived: Int
    public let totalBytes: Int
    public let elapsedSeconds: Double

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(bytesReceived) / Double(totalBytes))
    }

    public var megabytesPerSecond: Double {
        guard elapsedSeconds > 0 else { return 0 }
        return (Double(bytesReceived) / 1_048_576.0) / elapsedSeconds
    }
}

public struct DownloadedPhoto: Sendable {
    public let info: PTPObjectInfo
    public let data: Data
    public let durationSeconds: Double
    public let chunkRequests: Int

    public init(info: PTPObjectInfo, data: Data, durationSeconds: Double, chunkRequests: Int = 1) {
        self.info = info
        self.data = data
        self.durationSeconds = durationSeconds
        self.chunkRequests = chunkRequests
    }

    public var megabytesPerSecond: Double {
        guard durationSeconds > 0 else { return 0 }
        return (Double(data.count) / 1_048_576.0) / durationSeconds
    }
}

public enum FujiError: Error, LocalizedError, Equatable {
    case notConnected
    case alreadyConnected
    case connectionFailed(String)
    case connectionClosedByCamera
    case timeout(String)
    case handshakeRejected(type: UInt32, reason: UInt32?)
    case invalidPacket(String)
    case ptpError(op: UInt16, code: UInt16)
    case emptyPayload(handle: UInt32)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Fujifilm camera."
        case .alreadyConnected:
            return "Already connected to a camera."
        case let .connectionFailed(reason):
            return "Connection failed: \(reason)"
        case .connectionClosedByCamera:
            return "The camera closed the Wi-Fi connection."
        case let .timeout(op):
            return "Timed out waiting for camera (\(op))."
        case let .handshakeRejected(type, reason):
            if let reason = reason {
                let hex = String(format: "0x%04X", reason)
                switch reason {
                case 0x2019:
                    return "Camera rejected pairing (\(hex)): X100F is expecting a previously paired app/device. On your X100F Wireless screen, press CHANGE / Switch Destination (or Reset Wireless Settings), then tap Connect again."
                case 0x201E:
                    return "Camera already has an active Wi-Fi session (\(hex)). Close Fuji Cam Remote and restart Wireless Communication on the X100F."
                case 0x201D:
                    return "Camera rejected protocol magic (\(hex))."
                default:
                    return "Camera rejected PTP/IP handshake (packet 0x\(String(type, radix: 16)), reason \(hex))."
                }
            }
            return "Camera rejected PTP/IP handshake (packet type 0x\(String(type, radix: 16)))."
        case let .invalidPacket(detail):
            return "Invalid camera packet: \(detail)"
        case let .ptpError(op, code):
            return String(format: "Camera returned PTP error 0x%04X for op 0x%04X.", code, op)
        case let .emptyPayload(handle):
            return "Camera returned 0 bytes for object #\(handle)."
        case .cancelled:
            return "Transfer cancelled."
        }
    }
}
