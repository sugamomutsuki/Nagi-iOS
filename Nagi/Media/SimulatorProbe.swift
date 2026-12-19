#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CoreGraphics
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
        // Only the disposable simulator receives this 120-frame test clip.
        let url = URL.documentsDirectory.appendingPathComponent(".NagiFixture.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Failure("CI did not install the video fixture")
        }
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
}
#endif
