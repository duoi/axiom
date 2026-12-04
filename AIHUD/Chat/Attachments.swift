import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AttachmentError: Equatable, Error {
    case tooMany
    case tooLarge
    case binary
    case unsupported
    case unreadableImage
}

enum AttachmentPolicy {
    static let maxFiles = 4
    static let maxBytes = 4 * 1024 * 1024

    private static let textExtensions: Set<String> = [
        "txt", "md", "json", "swift", "csv", "html", "css", "js", "ts", "py", "xml", "yaml", "yml", "log", "sh"
    ]
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff"
    ]

    static func prepare(data: Data, filename: String, existingCount: Int) -> Result<Chip, AttachmentError> {
        if existingCount >= maxFiles {
            return .failure(.tooMany)
        }
        if data.count > maxBytes {
            return .failure(.tooLarge)
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        if textExtensions.contains(ext) {
            if data.contains(0) {
                return .failure(.binary)
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return .failure(.binary)
            }
            return .success(Chip(id: UUID(), name: filename, payload: .text(text)))
        }
        if imageExtensions.contains(ext) {
            guard let jpeg = jpegData(from: data) else {
                return .failure(.unreadableImage)
            }
            if jpeg.count > maxBytes {
                return .failure(.tooLarge)
            }
            return .success(Chip(id: UUID(), name: filename, payload: .jpeg(jpeg)))
        }
        return .failure(.unsupported)
    }

    private static func jpegData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
