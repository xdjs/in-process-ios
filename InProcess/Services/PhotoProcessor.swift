import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct PreparedPhoto {
    let data: Data
    let mime: String
    let fileExtension: String
    var capturedAt: Date? = nil
    var alterations: [String] = []
}
struct PreparedVideo {
    let fileURL: URL
    let mime: String
    let fileExtension: String
    let posterJPEG: Data
    let posterImage: UIImage
    var capturedAt: Date? = nil
}
enum PhotoProcessor {
    // A local memory safety guard for still photos, not a claimed service upload limit. Never shrink to fit.
    static let maximumInputBytes = 100 * 1024 * 1024
    // Matches In Process web client's 222 MiB ceiling for disk-streamed video uploads.
    static let maximumVideoBytes = 222 * 1024 * 1024
    static func prepare(_ data: Data) throws -> Data { try inspect(data).data }
    static func format(_ identifier: String) throws -> (mime: String, ext: String) {
        switch identifier {
        case UTType.jpeg.identifier: return ("image/jpeg", "jpg")
        case UTType.png.identifier: return ("image/png", "png")
        case UTType.heic.identifier: return ("image/heic", "heic")
        case UTType.heif.identifier: return ("image/heif", "heif")
        default: throw AppError.message("This still-image format has not been verified for publication. Choose JPEG, PNG, or HEIC; the app will not silently alter it.")
        }
    }
    static func videoFormat(_ identifier: String) throws -> (mime: String, ext: String) {
        switch identifier {
        case UTType.quickTimeMovie.identifier: return ("video/quicktime", "mov")
        case UTType.mpeg4Movie.identifier: return ("video/mp4", "mp4")
        case "com.apple.m4v-video": return ("video/mp4", "m4v")
        default: throw AppError.message("This video format has not been verified for publication. Choose MOV or MP4; the app will not silently convert it.")
        }
    }
    static func mediaFormat(_ identifier: String) throws -> (mime: String, ext: String) {
        if let still = try? format(identifier) { return still }
        return try videoFormat(identifier)
    }
    static func inspectVideo(at fileURL: URL, uniformTypeIdentifier: String? = nil) async throws -> PreparedVideo {
        let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw AppError.message("This video file is empty.") }
        guard size <= maximumVideoBytes else {
            throw AppError.message("This video exceeds the app’s 222 MB upload limit. Try a shorter or smaller video.")
        }
        let identifier = uniformTypeIdentifier
            ?? UTType(filenameExtension: fileURL.pathExtension)?.identifier
            ?? ""
        let format = try videoFormat(identifier)
        let asset = AVURLAsset(url: fileURL)
        let playable = try await asset.load(.isPlayable)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard playable, !videoTracks.isEmpty else {
            throw AppError.message("Choose a readable video, such as MOV or MP4.")
        }
        let capturedAt = try? await asset.load(.creationDate)?.load(.dateValue)
        let (posterJPEG, posterImage) = try await extractPoster(from: asset)
        return PreparedVideo(
            fileURL: fileURL,
            mime: format.mime,
            fileExtension: format.ext,
            posterJPEG: posterJPEG,
            posterImage: posterImage,
            capturedAt: capturedAt
        )
    }
    static func posterJPEG(forVideoAt fileURL: URL) async throws -> Data {
        try await extractPoster(from: AVURLAsset(url: fileURL)).jpeg
    }
    private static func extractPoster(from asset: AVAsset) async throws -> (jpeg: Data, image: UIImage) {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let duration = (try? await asset.load(.duration)) ?? .zero
        let targetSeconds = duration.seconds.isFinite && duration.seconds > 0.5 ? 0.5 : 0
        let preferredTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        let cgImage: CGImage
        if let result = try? await generator.image(at: preferredTime) {
            cgImage = result.image
        } else if targetSeconds > 0, let fallback = try? await generator.image(at: .zero) {
            cgImage = fallback.image
        } else {
            throw AppError.message("Could not generate a preview frame for this video.")
        }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: 0.85) else {
            throw AppError.message("Could not encode a preview frame for this video.")
        }
        return (jpeg, uiImage)
    }
    static func inspect(_ data: Data) throws -> PreparedPhoto {
        guard data.count <= maximumInputBytes else { throw AppError.message("This rendition exceeds the app’s 100 MB preparation safety limit. It has not been resized or uploaded.") }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            throw AppError.message("Choose a readable single still photo, such as JPEG, HEIC, or PNG.")
        }
        let format = try format(type)
        // Orientation and all embedded metadata are part of the unchanged resource.
        return PreparedPhoto(data: data, mime: format.mime, fileExtension: format.ext, capturedAt: captureDate(from: properties))
    }
    static func captureDate(from properties: [String: Any], fallbackTimeZone: TimeZone = .current) -> Date? {
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let candidates: [(String?, String?)] = [
            (exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String, exif?[kCGImagePropertyExifOffsetTimeOriginal as String] as? String),
            (exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String, exif?[kCGImagePropertyExifOffsetTimeDigitized as String] as? String),
            (tiff?[kCGImagePropertyTIFFDateTime as String] as? String, exif?[kCGImagePropertyExifOffsetTime as String] as? String),
        ]
        for (rawDate, rawOffset) in candidates {
            guard let dateString = rawDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !dateString.isEmpty, !dateString.hasPrefix("0000") else { continue }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            if let offset = rawOffset?.trimmingCharacters(in: .whitespacesAndNewlines), !offset.isEmpty {
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ssXXXXX"
                if let parsed = formatter.date(from: dateString + offset) { return parsed }
            }
            formatter.timeZone = fallbackTimeZone
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            if let parsed = formatter.date(from: dateString) { return parsed }
        }
        return nil
    }
    /// Only a caller with a verified incompatibility may request conversion. No
    /// current service requirement invokes this; unknown support is never enough.
    static func convertToPNG(_ data: Data, verifiedReason: String) throws -> PreparedPhoto {
        guard !verifiedReason.isEmpty, data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw AppError.message("This photo cannot be converted safely.") }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw AppError.message("Conversion is unavailable.") }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else { throw AppError.message("Conversion failed; the source is unchanged.") }
        var result = try inspect(output as Data)
        let convertedSource = CGImageSourceCreateWithData(result.data as CFData, nil)!
        let before = properties as? [String: Any] ?? [:]
        let after = CGImageSourceCopyPropertiesAtIndex(convertedSource, 0, nil) as? [String: Any] ?? [:]
        let metadataKeys = [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary,
                            kCGImagePropertyIPTCDictionary, kCGImagePropertyTIFFDictionary,
                            kCGImagePropertyOrientation, kCGImagePropertyProfileName]
        let changed = metadataKeys.contains { key in
            guard let old = before[key as String] as? NSObject else { return false }
            return !old.isEqual(after[key as String])
        }
        if changed { result.alterations = ["Some embedded metadata changed during conversion for \(verifiedReason)."] }
        return result
    }
}
