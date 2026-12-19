import AVFoundation
import CryptoKit
import SwiftUI
import UIKit

struct VideoPoster: View {
    let movie: Movie
    @State private var poster: PosterFrame?

    private var identity: String {
        "\(movie.id)|\(movie.size)|\(movie.modified.timeIntervalSinceReferenceDate)"
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 125
            let current = poster?.identity == identity ? poster : nil
            ZStack {
                LinearGradient(colors: [Color(uiColor: .secondarySystemFill),
                                        Color(uiColor: .tertiarySystemFill)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if let image = current?.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    Image(systemName: "film")
                        .font(compact ? .body : .title2)
                        .foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let duration = current?.duration {
                    Text(duration)
                        .font(.system(size: compact ? 10 : 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 5))
                        .padding(compact ? 5 : 8)
                }
            }
        }
        .task(id: identity, priority: .utility) {
            let result = await PosterCache.shared.fetch(movie.url, identity: identity)
            if !Task.isCancelled { poster = result }
        }
    }
}

private final class PosterFrame: Sendable {
    let identity: String
    let image: UIImage?
    let duration: String?

    init(identity: String, image: UIImage?, seconds: Int) {
        self.identity = identity
        self.image = image
        if seconds >= 3600 {
            duration = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        } else if seconds > 0 {
            duration = String(format: "%d:%02d", seconds / 60, seconds % 60)
        } else {
            duration = nil
        }
    }
}

private actor PosterCache {
    static let shared = PosterCache()

    private struct Record: Codable {
        let jpeg: Data
        let seconds: Int
    }

    private let memory = NSCache<NSString, PosterFrame>()
    private let directory = URL.cachesDirectory.appending(path: "VideoPosters-v1", directoryHint: .isDirectory)
    private var writes = 0
    private var freeSlots = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private init() {
        memory.countLimit = 72
        memory.totalCostLimit = 32 * 1024 * 1024
    }

    func fetch(_ url: URL, identity: String) async -> PosterFrame? {
        if let cached = memory.object(forKey: identity as NSString) { return cached }
        guard !Task.isCancelled else { return nil }
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appending(path: name)
        if let data = try? Data(contentsOf: file),
           let record = try? PropertyListDecoder().decode(Record.self, from: data),
           let image = UIImage(data: record.jpeg) {
            return remember(identity, image: image.preparingForDisplay() ?? image, seconds: record.seconds)
        }

        // An actor can reenter during frame extraction. Limit concurrent decoders while scrolling.
        if freeSlots > 0 {
            freeSlots -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty { freeSlots += 1 }
            else { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return nil }
        if let cached = memory.object(forKey: identity as NSString) { return cached }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        guard let time = try? await asset.load(.duration), !Task.isCancelled else { return nil }
        let duration = time.seconds
        let seconds = duration.isFinite && duration > 0 && duration < Double(Int32.max)
            ? max(1, Int(duration.rounded())) : 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 512, height: 360)
        let point = CMTime(seconds: min(Double(seconds) * 0.1, 20), preferredTimescale: 600)
        var frame = try? await generator.image(at: point)
        if frame == nil && !Task.isCancelled { frame = try? await generator.image(at: .zero) }
        guard !Task.isCancelled else { return nil }
        guard let frame else { return PosterFrame(identity: identity, image: nil, seconds: seconds) }
        let image = UIImage(cgImage: frame.image)
        if let jpeg = image.jpegData(compressionQuality: 0.78),
           let encoded = try? PropertyListEncoder().encode(Record(jpeg: jpeg, seconds: seconds)) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? encoded.write(to: file, options: .atomic)
            if writes % 48 == 0 { trimDisk() }
            writes += 1
        }
        return remember(identity, image: image, seconds: seconds)
    }

    private func remember(_ key: String, image: UIImage, seconds: Int) -> PosterFrame {
        let result = PosterFrame(identity: key, image: image, seconds: seconds)
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 512 * 360 * 4
        memory.setObject(result, forKey: key as NSString, cost: cost)
        return result
    }

    private func trimDisk() {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? manager.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles) else { return }
        let entries = urls.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return (url: url, date: values?.contentModificationDate ?? .distantPast, bytes: values?.fileSize ?? 0)
        }
        var used = 0
        for entry in entries.sorted(by: { $0.date > $1.date }) {
            used += entry.bytes
            if used > 96 * 1024 * 1024 { try? manager.removeItem(at: entry.url) }
        }
    }
}
