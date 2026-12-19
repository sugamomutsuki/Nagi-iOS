#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// Only run on explicit request from the simulator harness. No external media or photo access.
@MainActor
enum SimulatorProbe {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func run() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Nagi-\(UUID().uuidString).mp4")
        try await render(url)
        let info = await MovieMetadata.load(url: url)
        guard info.width == 640, info.height == 360, info.isLandscape,
              abs(info.duration - 8) < 0.1, abs(info.frameRate - 15) < 0.1,
              info.container == "MP4", info.videoCodec == "H.264", (info.fileSize ?? 0) > 0 else {
            throw Failure("Invalid test movie metadata: \(info.rows)")
        }

        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw Failure("Video is not playable") }
        var previous: Data?
        for second: Int64 in [1, 6] {
            let png = try await FrameExporter.pngData(url: url, time: CMTime(value: second, timescale: 1))
            guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == 640, image.height == 360, previous != png else {
                throw Failure("Invalid or repeated PNG frame at \(second) s")
            }
            previous = png
        }
        return url
    }

    private static func render(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ])
        guard writer.canAdd(input) else { throw Failure("H.264 video input unavailable") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure("Start failed: \(String(describing: writer.error))") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw Failure("Missing pixel buffer pool") }
        let deadline = Date().addingTimeInterval(40)
        for frame in 0..<120 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else {
                    throw Failure("Writer stalled: \(String(describing: writer.error))")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { throw Failure("Frame allocation failed") }
                try draw(buffer, phase: CGFloat(frame) / 120)
                let time = CMTime(value: Int64(frame), timescale: 15)
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw Failure("Frame write failed: \(String(describing: writer.error))")
                }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 8, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure("Finish failed: \(String(describing: writer.error))") }
    }

    private static func draw(_ buffer: CVPixelBuffer, phase: CGFloat) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw Failure("Frame buffer is inaccessible")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: space, bitmapInfo: bitmap),
            let sky = CGGradient(colorSpace: space, colorComponents: [
                1, 0.54, 0.3, 1, 0.18, 0.32, 0.65, 1
            ], locations: nil, count: 2) else { throw Failure("Failed to create drawing context") }
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: 134),
                                   end: CGPoint(x: 0, y: 360), options: [])
        context.setFillColor(red: 1, green: 0.93, blue: 0.73, alpha: 1)
        context.fillEllipse(in: CGRect(x: 68 + phase * 430, y: 196 - phase * 64, width: 66, height: 66))
        context.setFillColor(red: 0.04, green: 0.23, blue: 0.38, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 134))
        for i in 0..<14 {
            context.setFillColor(red: 1, green: 0.73, blue: 0.46, alpha: CGFloat(i + 1) / 18)
            let wave = sin(CGFloat(i * 5) + phase * 22)
            let length = CGFloat(62 - i * 2) + wave * 14
            context.fill(CGRect(x: 101 + phase * 430 - length / 2 + wave * 9, y: CGFloat(i * 9 + 7),
                                width: length, height: 3))
        }
    }
}
#endif
