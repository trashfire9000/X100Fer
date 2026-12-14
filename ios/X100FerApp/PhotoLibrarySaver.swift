import Foundation
import Photos

enum PhotoLibraryError: Error, LocalizedError {
    case permissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Photos library access was denied. Enable Photos access for X100Fer in iOS Settings."
        case let .saveFailed(reason):
            return "Failed to save photo to Photos: \(reason)"
        }
    }
}

/// Saves full-resolution JPEG bytes directly to the iOS Photos library while preserving
/// original Fujifilm EXIF, Film Simulation MakerNotes, and original filename.
enum PhotoLibrarySaver {
    static let albumName = "X100Fer"

    static func ensureAuthorized() async throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .authorized || current == .limited {
            return
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw PhotoLibraryError.permissionDenied
        }
    }

    static func parseCaptureDate(_ ptpDate: String) -> Date? {
        let stamp = String(ptpDate.prefix(15))
        guard stamp.utf8.count == 15 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        guard let date = formatter.date(from: stamp), formatter.string(from: date) == stamp else {
            return nil
        }
        return date
    }

    static func resolveAlbumIdentifier(fileIntoAlbum: Bool) async throws -> String? {
        guard fileIntoAlbum else { return nil }
        try await ensureAuthorized()
        return try await fetchOrCreateAlbum(named: albumName)?.localIdentifier
    }

    static func saveJPEG(
        data: Data,
        filename: String,
        captureDate: Date? = nil,
        fileIntoAlbum: Bool = true,
        albumIdentifier: String? = nil
    ) async throws {
        try await ensureAuthorized()

        let album: PHAssetCollection?
        if let albumIdentifier = albumIdentifier {
            album = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumIdentifier],
                options: nil
            ).firstObject
        } else if fileIntoAlbum {
            album = try await fetchOrCreateAlbum(named: albumName)
        } else {
            album = nil
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = filename
                request.addResource(with: .photo, data: data, options: options)
                if let captureDate = captureDate {
                    request.creationDate = captureDate
                }

                if let album = album,
                   let placeholder = request.placeholderForCreatedAsset,
                   let albumChangeRequest = PHAssetCollectionChangeRequest(for: album) {
                    albumChangeRequest.addAssets([placeholder] as NSFastEnumeration)
                }
            }) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibraryError.saveFailed(error?.localizedDescription ?? "Unknown error"))
                }
            }
        }
    }

    private static func fetchOrCreateAlbum(named title: String) async throws -> PHAssetCollection? {
        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "title = %@", title)
        if let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: fetchOptions).firstObject {
            return existing
        }

        var localIdentifier: String?
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                localIdentifier = req.placeholderForCreatedAssetCollection.localIdentifier
            }) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibraryError.saveFailed(error?.localizedDescription ?? "Could not create album"))
                }
            }
        }

        guard let id = localIdentifier else { return nil }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }
}
