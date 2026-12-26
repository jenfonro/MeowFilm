// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Photos
import UIKit

/// Saves a login QR code to the system photo library using add-only authorization.
public enum PhotoLibraryImageSaver {
    public enum SaveError: LocalizedError, Sendable {
        case permissionDenied
        case encodingFailed

        public var errorDescription: String? {
            switch self {
            case .permissionDenied: return "无相册添加权限，请在系统设置中开启"
            case .encodingFailed: return "二维码图片生成失败"
            }
        }
    }

    public static func save(_ image: UIImage) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.permissionDenied
        }
        guard let data = opaquePNG(from: image) else {
            throw SaveError.encodingFailed
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
        }
    }

    /// Composites onto an opaque white canvas so dark-mode photo clients can still scan the code.
    private static func opaquePNG(from image: UIImage) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let opaque = renderer.image { _ in
            UIColor.white.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return opaque.pngData()
    }
}
#endif
