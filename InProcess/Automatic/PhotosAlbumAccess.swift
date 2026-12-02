import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor final class PhotosAlbumAccess: NSObject, AlbumAccess, PHPhotoLibraryChangeObserver {
    var changed: (() -> Void)?
    private var observing = false
    override init() { super.init(); observeIfDecided() }
    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    /// Registering a change observer before the user has answered makes iOS show the
    /// Photos prompt at launch, ahead of sign-in. Wait until a decision exists.
    private func observeIfDecided() {
        guard !observing, PHPhotoLibrary.authorizationStatus(for: .readWrite) != .notDetermined else { return }
        PHPhotoLibrary.shared().register(self); observing = true
    }
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        DevelopmentLog.shared.emit(.libraryChange, .library)
        Task { @MainActor [weak self] in self?.changed?() }
    }
    func requestAccess() async -> Bool {
        return await DevelopmentLog.shared.trace(.permission, .library) {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            DevelopmentLog.shared.emit(.permission, .library, [.status: .number(status.rawValue), .prompt: .flag(status == .notDetermined)])
            if status != .notDetermined { return status == .authorized }
            let result = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            DevelopmentLog.shared.emit(.permission, .library, [.status: .number(result.rawValue), .authorized: .flag(result == .authorized), .prompt: .flag(true)])
            observeIfDecided()
            return result == .authorized
        }
    }
    var authorizationStatus: PhotosAccessStatus {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notRequested
        @unknown default: .unknown
        }
    }
    /// Small local rendition for history rows. Never fetches from iCloud.
    func thumbnail(for assetID: String, side: CGFloat) async -> UIImage? {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat; options.isNetworkAccessAllowed = false; options.resizeMode = .fast
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
    func albumName(for id: String) throws -> String {
        guard authorizationStatus == .full else { throw LibraryProblem.permission }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw LibraryProblem.missingAlbum
        }
        return album.localizedTitle ?? "Untitled album"
    }
    func albums() throws -> [AlbumChoice] {
        return try DevelopmentLog.shared.trace(.albumList, .library) {
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
            var result: [AlbumChoice] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { album, _, _ in
                if album.localizedTitle == "In Process" {
                    result.append(AlbumChoice(id: album.localIdentifier, name: album.localizedTitle ?? "In Process", count: PHAsset.fetchAssets(in: album, options: nil).count))
                }
            }
            return result
        }
    }
    func createAlbum() async throws -> String {
        return try await DevelopmentLog.shared.trace(.albumCreate, .library) {
            var identifier: String?
            try await PHPhotoLibrary.shared().performChanges {
                identifier = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "In Process").placeholderForCreatedAssetCollection.localIdentifier
            }
            guard let identifier else { throw AppError.message("Could not create the album.") }
            return identifier
        }
    }
    private static func chronologicalFetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return options
    }
    func add(_ assetIDs: [String], to album: String) async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject else { throw LibraryProblem.missingAlbum }
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: Self.chronologicalFetchOptions()).enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        guard !assets.isEmpty else { return }
        assets.sort { lhs, rhs in
            switch (lhs.creationDate, rhs.creationDate) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.localIdentifier < rhs.localIdentifier
            }
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: collection)?.addAssets(assets as NSArray)
        }
    }
    func remove(_ assetIDs: [String], from album: String) async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject else { throw LibraryProblem.missingAlbum }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count > 0 else { return }
        // Album membership only: this never deletes the photo itself.
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: collection)?.removeAssets(assets)
        }
    }
    func data(for assetID: String) async throws -> Data { try await Self.currentData(id: assetID) }
    func mediaFile(for assetID: String) async throws -> URL { try await Self.currentFile(id: assetID) }
    func posterData(for assetID: String) async throws -> Data? {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaType == .video else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        let image: UIImage? = await withCheckedContinuation { continuation in
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 1600, height: 1600),
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !degraded, !resumed else { return }
                resumed = true
                continuation.resume(returning: image)
            }
        }
        return image?.jpegData(compressionQuality: 0.85)
    }
    static func asset(_ id: String) throws -> PHAsset {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { throw AppError.message("This item is no longer available in Photos.") }
        guard asset.mediaType == .image || asset.mediaType == .video else { throw AppError.message("Only photos and videos are supported.") }
        return asset
    }
    static func resource(_ asset: PHAsset) throws -> PHAssetResource {
        let resources = PHAssetResource.assetResources(for: asset)
        let index = try resourceIndex(types: resources.map(\.type), mediaType: asset.mediaType)
        let resource = resources[index]
        _ = asset.mediaType == .video
            ? try PhotoProcessor.videoFormat(resource.uniformTypeIdentifier)
            : try PhotoProcessor.format(resource.uniformTypeIdentifier)
        return resource
    }
    func photos(in album: String) async throws -> [LibraryPhoto] {
        return try await DevelopmentLog.shared.trace(.scan, .library) {
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject else { throw LibraryProblem.missingAlbum }
            var result: [LibraryPhoto] = []
            var other = 0; var unsupported = 0
            PHAsset.fetchAssets(in: collection, options: Self.chronologicalFetchOptions()).enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else {
                    other += 1; return
                }
                let resource = try? Self.resource(asset)
                let format = resource.flatMap {
                    asset.mediaType == .video
                        ? (try? PhotoProcessor.videoFormat($0.uniformTypeIdentifier))
                        : (try? PhotoProcessor.format($0.uniformTypeIdentifier))
                }
                if format == nil { unsupported += 1 }
                // Keep unsupported items visible in the queue; submission reports an item error.
                result.append(LibraryPhoto(id: asset.localIdentifier,
                    revision: String(asset.modificationDate?.timeIntervalSince1970 ?? asset.creationDate?.timeIntervalSince1970 ?? 0),
                    mime: format?.mime ?? (asset.mediaType == .video ? "video/unsupported" : "application/octet-stream"), fileExtension: format?.ext ?? "unsupported",
                    creationDate: asset.creationDate))
            }
            result.sort { lhs, rhs in
                switch (lhs.creationDate, rhs.creationDate) {
                case let (a?, b?) where a != b: return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: return lhs.id < rhs.id
                }
            }
            DevelopmentLog.shared.emit(.mediaInventory, .library, [.eligible: .number(result.count), .skippedVideo: .number(0), .skippedOther: .number(other), .unsupported: .number(unsupported)])
            return result
        }
    }
    static func resourceIndex(types: [PHAssetResourceType]) throws -> Int {
        try resourceIndex(types: types, mediaType: .image)
    }
    static func resourceIndex(types: [PHAssetResourceType], mediaType: PHAssetMediaType) throws -> Int {
        let edited = types.contains(.adjustmentData)
        switch mediaType {
        case .image:
            guard let index = types.firstIndex(of: edited ? .fullSizePhoto : .photo) else {
                throw AppError.message("Photos has not supplied this photo’s current rendered still. Open it in Photos to finish downloading or rendering edits, then retry.")
            }
            return index
        case .video:
            guard let index = types.firstIndex(of: edited ? .fullSizeVideo : .video) else {
                throw AppError.message("Photos has not supplied this video’s current rendered file. Open it in Photos to finish downloading or rendering edits, then retry.")
            }
            return index
        default:
            throw AppError.message("Only photos and videos are supported.")
        }
    }
    static func currentData(id: String, networkAllowed: Bool = true) async throws -> Data {
        try await resourceData(resource(asset(id)), networkAllowed: networkAllowed)
    }
    static func currentFile(id: String, networkAllowed: Bool = true) async throws -> URL {
        let item = try asset(id)
        let res = try resource(item)
        let limit = item.mediaType == .video ? PhotoProcessor.maximumVideoBytes : PhotoProcessor.maximumInputBytes
        return try await resourceFile(res, networkAllowed: networkAllowed, maxBytes: limit)
    }
    static func resourceFile(_ resource: PHAssetResource, networkAllowed: Bool, maxBytes: Int) async throws -> URL {
        return try await DevelopmentLog.shared.trace(.photoPrepare, .library) {
            let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = networkAllowed
            let ext = (try? PhotoProcessor.mediaFormat(resource.uniformTypeIdentifier).ext) ?? "bin"
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
            do {
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: temporary, options: options)
                try Task.checkCancellation()
                let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= maxBytes else {
                    try? FileManager.default.removeItem(at: temporary)
                    let limitMB = maxBytes / (1024 * 1024)
                    throw AppError.message("This rendition exceeds the app’s \(limitMB) MB upload limit. It has not been altered.")
                }
                return temporary
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
        }
    }
    static func resourceData(_ resource: PHAssetResource, networkAllowed: Bool) async throws -> Data {
        let temporary = try await resourceFile(resource, networkAllowed: networkAllowed, maxBytes: PhotoProcessor.maximumInputBytes)
        defer { try? FileManager.default.removeItem(at: temporary) }
        return try Data(contentsOf: temporary)
    }
}
