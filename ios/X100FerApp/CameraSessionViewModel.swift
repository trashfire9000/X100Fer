import Foundation
import SwiftUI
import UIKit
import FujiPTP

enum ConnectionPhase: Equatable {
    case disconnected
    case connecting(String)
    case connected(FujiSessionInfo)
    case failed(String)
}

struct BatchTransferState: Equatable {
    var currentIndex: Int
    var totalCount: Int
    var currentFilename: String
    var currentProgress: Double
    var speedMBps: Double
    var completedCount: Int
}

@MainActor
final class CameraSessionViewModel: ObservableObject {
    @Published var host: String = FujiConstants.defaultHost
    @Published var portText: String = String(FujiConstants.commandPort)
    @Published var clientName: String = "X100Fer"
    @Published var pinToWiFi: Bool = true
    @Published var fileIntoAlbum: Bool = true

    @Published var phase: ConnectionPhase = .disconnected
    @Published var handles: [UInt32] = []
    @Published var thumbnails: [UInt32: UIImage] = [:]
    @Published var objectInfos: [UInt32: PTPObjectInfo] = [:]
    @Published var selectedHandles: Set<UInt32> = []
    @Published var savedHandles: Set<UInt32> = []
    @Published var transferState: BatchTransferState?
    @Published var lastBannerMessage: String?
    @Published var logs: [String] = []

    private var client: FujiClient?
    private var pendingThumbnails: [UInt32] = []
    private var thumbnailWorkerTask: Task<Void, Never>?
    private var activeTransferTask: Task<Void, Never>?

    private static var logFileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("x100fer-last.log")
    }

    init() {
        if let url = Self.logFileURL,
           let saved = try? String(contentsOf: url, encoding: .utf8),
           !saved.isEmpty {
            let previous = saved.components(separatedBy: .newlines).filter { !$0.isEmpty }
            logs = ["--- Previous session log ---"] + previous.suffix(120) + ["--- New session ---"]
        }
    }

    var isTransferring: Bool {
        transferState != nil
    }

    func connect() {
        let parsedPort = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? FujiConstants.commandPort
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        let trimmedName = clientName.trimmingCharacters(in: .whitespaces)
        let config = FujiClientConfiguration(
            host: trimmedHost.isEmpty ? FujiConstants.defaultHost : trimmedHost,
            port: parsedPort,
            clientName: trimmedName.isEmpty ? "X100Fer" : trimmedName,
            pinToWiFi: pinToWiFi
        )

        phase = .connecting("Connecting to \(config.host):\(config.port)...")
        lastBannerMessage = nil
        appendLog("Starting connection to \(config.host):\(config.port) (pinToWiFi=\(config.pinToWiFi))")

        let newClient = FujiClient(configuration: config, onLog: { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        })
        self.client = newClient

        Task {
            do {
                let info = try await newClient.connect { [weak self] status in
                    Task { @MainActor in
                        self?.phase = .connecting(status)
                    }
                }
                let orderedHandles = await newClient.handles(newestFirst: true)
                self.handles = orderedHandles
                self.thumbnails.removeAll()
                self.objectInfos.removeAll()
                self.selectedHandles.removeAll()
                self.pendingThumbnails.removeAll()
                self.thumbnailWorkerTask?.cancel()
                self.thumbnailWorkerTask = nil
                self.phase = .connected(info)
                self.appendLog("Ready: \(info.cameraName) — state=\(info.cameraState), count=\(orderedHandles.count), remoteVer=\(info.remoteVersion.map { String(format: "0x%X", $0) } ?? "nil")")
            } catch {
                self.phase = .failed(error.localizedDescription)
                self.appendLog("Connect error: \(error.localizedDescription)")
            }
        }
    }

    func disconnect() {
        activeTransferTask?.cancel()
        activeTransferTask = nil
        thumbnailWorkerTask?.cancel()
        thumbnailWorkerTask = nil
        transferState = nil
        UIApplication.shared.isIdleTimerDisabled = false

        let existing = client
        client = nil
        handles = []
        thumbnails.removeAll()
        objectInfos.removeAll()
        selectedHandles.removeAll()
        pendingThumbnails.removeAll()
        phase = .disconnected

        Task {
            await existing?.disconnect()
        }
    }

    func loadThumbnailIfNeeded(for handle: UInt32) {
        guard thumbnails[handle] == nil else { return }
        if !pendingThumbnails.contains(handle) {
            pendingThumbnails.append(handle)
            // Keep queue sorted ascending so popLast() loads newest/top-of-viewport photos first.
            pendingThumbnails.sort()
            if pendingThumbnails.count > 48 {
                pendingThumbnails.removeFirst(pendingThumbnails.count - 48)
            }
        }
        startThumbnailWorkerIfNeeded()
    }

    private func startThumbnailWorkerIfNeeded() {
        guard thumbnailWorkerTask == nil, !isTransferring, let client = client else { return }
        thumbnailWorkerTask = Task {
            defer { thumbnailWorkerTask = nil }
            while !Task.isCancelled && !isTransferring {
                guard let handle = pendingThumbnails.popLast() else { break }
                if thumbnails[handle] != nil { continue }
                do {
                    let jpegData = try await client.fetchThumbnail(handle: handle)
                    if let image = UIImage(data: jpegData) {
                        thumbnails[handle] = image
                    } else {
                        appendLog("Thumb #\(handle): UIImage failed to decode \(jpegData.count) bytes")
                    }
                } catch {
                    if Task.isCancelled { break }
                    appendLog("Thumb #\(handle) skipped: \(error.localizedDescription)")
                }
            }
        }
    }

    func loadObjectInfoIfNeeded(for handle: UInt32) async -> PTPObjectInfo? {
        if let cached = objectInfos[handle] {
            return cached
        }
        guard let client = client else { return nil }
        do {
            let info = try await client.fetchObjectInfo(handle: handle, enableExactSize: false)
            objectInfos[handle] = info
            return info
        } catch {
            appendLog("ObjectInfo #\(handle) failed: \(error.localizedDescription)")
            return nil
        }
    }

    func toggleSelection(_ handle: UInt32) {
        if selectedHandles.contains(handle) {
            selectedHandles.remove(handle)
        } else {
            selectedHandles.insert(handle)
        }
    }

    func selectLatest(_ count: Int) {
        selectedHandles = Set(handles.prefix(count))
    }

    func clearSelection() {
        selectedHandles.removeAll()
    }

    func downloadSelected() {
        let orderedSelection = handles.filter { selectedHandles.contains($0) }
        guard !orderedSelection.isEmpty else { return }
        download(handles: orderedSelection)
    }

    func downloadSingle(_ handle: UInt32) {
        download(handles: [handle])
    }

    func cancelTransfer() {
        activeTransferTask?.cancel()
        activeTransferTask = nil
        transferState = nil
        UIApplication.shared.isIdleTimerDisabled = false
        lastBannerMessage = "Transfer cancelled."
        appendLog("User cancelled transfer.")
    }

    private func download(handles toDownload: [UInt32]) {
        guard let client = client, !isTransferring else { return }

        // Pause background thumbnail loading so the full Wi-Fi pipe goes to downloads.
        thumbnailWorkerTask?.cancel()
        thumbnailWorkerTask = nil

        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "X100FerTransfer") { [weak self] in
            Task { @MainActor in
                self?.cancelTransfer()
            }
        }

        UIApplication.shared.isIdleTimerDisabled = true
        lastBannerMessage = nil

        activeTransferTask = Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                }
                self.transferState = nil
                self.activeTransferTask = nil
                self.startThumbnailWorkerIfNeeded()
            }

            let albumIdentifier: String?
            do {
                try await PhotoLibrarySaver.ensureAuthorized()
                albumIdentifier = try await PhotoLibrarySaver.resolveAlbumIdentifier(fileIntoAlbum: fileIntoAlbum)
            } catch {
                lastBannerMessage = error.localizedDescription
                appendLog(error.localizedDescription)
                return
            }

            struct PendingSave {
                let handle: UInt32
                let byteCount: Int
                let task: Task<Void, Error>
            }

            var savedCount = 0
            var totalBytes = 0
            var pendingSave: PendingSave?
            let batchStart = Date()

            @MainActor
            func flushPendingSave() async throws {
                guard let pending = pendingSave else { return }
                pendingSave = nil
                try await pending.task.value
                savedCount += 1
                totalBytes += pending.byteCount
                savedHandles.insert(pending.handle)
                selectedHandles.remove(pending.handle)
            }

            for (index, handle) in toDownload.enumerated() {
                if Task.isCancelled { break }

                let completedSoFar = savedCount
                transferState = BatchTransferState(
                    currentIndex: index + 1,
                    totalCount: toDownload.count,
                    currentFilename: objectInfos[handle]?.filename ?? String(format: "DSCF%04u.JPG", handle),
                    currentProgress: 0,
                    speedMBps: 0,
                    completedCount: completedSoFar
                )

                do {
                    // Download photo `i` over Wi-Fi while photo `i - 1` commits to Photos concurrently.
                    let photo = try await client.downloadPhoto(handle: handle) { [weak self] progress in
                        Task { @MainActor in
                            self?.transferState = BatchTransferState(
                                currentIndex: index + 1,
                                totalCount: toDownload.count,
                                currentFilename: progress.filename,
                                currentProgress: progress.fractionCompleted,
                                speedMBps: progress.megabytesPerSecond,
                                completedCount: completedSoFar
                            )
                        }
                    }

                    objectInfos[handle] = photo.info

                    // Ensure the previous PhotoKit commit finishes before queuing the next one
                    // so memory stays bounded while keeping the Wi-Fi link saturated.
                    try await flushPendingSave()

                    let photoData = photo.data
                    let filename = photo.info.filename
                    let captureDate = PhotoLibrarySaver.parseCaptureDate(photo.info.captureDate)
                    let shouldFileIntoAlbum = fileIntoAlbum
                    let saveTask = Task.detached(priority: .utility) {
                        try await PhotoLibrarySaver.saveJPEG(
                            data: photoData,
                            filename: filename,
                            captureDate: captureDate,
                            fileIntoAlbum: shouldFileIntoAlbum,
                            albumIdentifier: albumIdentifier
                        )
                    }
                    pendingSave = PendingSave(handle: handle, byteCount: photoData.count, task: saveTask)
                } catch {
                    if let pending = pendingSave {
                        pendingSave = nil
                        if (try? await pending.task.value) != nil {
                            savedCount += 1
                            totalBytes += pending.byteCount
                            savedHandles.insert(pending.handle)
                            selectedHandles.remove(pending.handle)
                        }
                    }
                    if Task.isCancelled { break }
                    let msg = "Failed on #\(handle): \(error.localizedDescription)"
                    appendLog(msg)
                    lastBannerMessage = msg
                    break
                }
            }

            if pendingSave != nil {
                do {
                    try await flushPendingSave()
                } catch {
                    if !Task.isCancelled {
                        let msg = "Failed saving final photo: \(error.localizedDescription)"
                        appendLog(msg)
                        lastBannerMessage = msg
                    }
                }
            }

            if savedCount > 0 {
                let elapsed = max(0.01, Date().timeIntervalSince(batchStart))
                let mb = Double(totalBytes) / 1_048_576.0
                let avgSpeed = mb / elapsed
                let summary = String(
                    format: "Saved %d photo%@ (%.1f MB at %.2f MB/s)",
                    savedCount,
                    savedCount == 1 ? "" : "s",
                    mb,
                    avgSpeed
                )
                lastBannerMessage = summary
                appendLog(summary)
            }
        }
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        logs.append(line)
        if logs.count > 250 {
            logs.removeFirst(logs.count - 250)
        }
        if let url = Self.logFileURL {
            let text = logs.suffix(150).joined(separator: "\n")
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
