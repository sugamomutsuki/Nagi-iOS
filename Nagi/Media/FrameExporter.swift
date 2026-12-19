import AVFoundation
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
enum FrameExporter {
    private enum Failure: LocalizedError {
        case unavailable, denied, restricted, encoding, save

        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法提取当前帧，请确认视频可读取。"
            case .denied: return "请在「设置」中允许 Nagi 将照片添加到相册。"
            case .restricted: return "此设备已限制向相册添加照片。"
            case .encoding: return "无法生成原分辨率 PNG。"
            case .save: return "保存到相册失败，请检查剩余空间和照片权限。"
            }
        }
    }

    static func savePNG(url: URL, time: CMTime, caption: SubtitleSnapshot? = nil) async throws {
        // Keep the tap time even when the first authorization sheet stays up for a while.
        var permission = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if permission == .notDetermined {
            permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        switch permission {
        case .authorized, .limited: break
        case .restricted: throw Failure.restricted
        default: throw Failure.denied
        }
        let data = try await pngData(url: url, time: time, caption: caption)
        try Task.checkCancellation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.png.identifier
                options.originalFilename = "Nagi-\(UUID().uuidString.prefix(12)).png"
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
            }
        } catch {
            throw Failure.save
        }
    }

    /// Decode the original file on the generic executor, independently of view size, UI and ambient light.
    nonisolated static func pngData(url: URL, time: CMTime, caption: SubtitleSnapshot? = nil) async throws -> Data {
        guard time.isNumeric else { throw Failure.unavailable }
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
              let range = try? await track.load(.timeRange), range.isValid else {
            throw Failure.unavailable
        }

        // Track end is exclusive. This also handles an audio-only tail after the last picture.
        let start = range.start
        let end = CMTimeRangeGetEnd(range)
        let tick = CMTime(value: 1, timescale: max(60_000, end.timescale))
        let target = max(start, min(time, CMTimeSubtract(end, tick)))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.apertureMode = .encodedPixels
        generator.maximumSize = .zero
        generator.dynamicRangePolicy = .matchSource
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame: CGImage
        do {
            frame = try await generator.image(at: target).image
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        if let caption {
            // Composite in source pixels, independent of the display scale and player controls.
            let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return autoreleasepool {
                UIGraphicsImageRenderer(bounds: bounds, format: format).pngData { _ in
                    UIImage(cgImage: frame).draw(in: bounds)
                    caption.draw(in: bounds)
                }
            }
        }
        // UIKit can encode HDR CGImages as 16-bit PNG. Never render a UIKit snapshot or use JPEG.
        guard let data = autoreleasepool(invoking: { UIImage(cgImage: frame).pngData() }) else {
            throw Failure.encoding
        }
        return data
    }
}
