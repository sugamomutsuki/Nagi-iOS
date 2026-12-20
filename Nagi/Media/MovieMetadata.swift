import AVFoundation
import Foundation

/// One time base for the transport, library and metadata panel. Retain a
/// nonzero countdown until the actual end, including a fractional last frame.
struct MovieClock {
    let seconds: Int
    let elapsedSeconds: Int
    let remainingSeconds: Int

    static func durationSeconds(_ duration: Double) -> Int {
        guard duration.isFinite, duration > 0, duration < Double(Int32.max) else { return 0 }
        return max(1, Int(duration.rounded()))
    }

    init(duration: Double, position: Double = 0) {
        let total = Self.durationSeconds(duration)
        let current = position.isFinite ? max(0, position) : 0
        let done = total == 0 || current >= duration
        seconds = total
        elapsedSeconds = done ? total : Int(current)
        remainingSeconds = done ? 0 : max(1, total - elapsedSeconds)
    }

    var total: String { Self.format(seconds) }
    var elapsed: String { Self.format(elapsedSeconds, hours: seconds >= 3600) }
    var remaining: String { Self.format(remainingSeconds, hours: seconds >= 3600) }

    static func format(_ value: Int, hours: Bool = false) -> String {
        let tail = String(format: "%02d:%02d", value / 60 % 60, value % 60)
        return hours || value >= 3600 ? "\(value / 3600):" + tail : tail
    }
}

/// Retain value data only. The player can release its previous item between videos.
struct MovieMetadata: Sendable {
    var width = 0
    var height = 0
    var duration: Double = 0
    var frameRate: Double = 0
    var fileSize: Int64?
    var container = "—"
    var videoCodec = "—"
    var audioCodec = "—"
    var videoBitRate: Double = 0
    var dynamicRange = "—"

    var isLandscape: Bool { width > height }

    var rows: [(label: String, value: String)] {
        let size = fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let fps = frameRate.formatted(.number.precision(.fractionLength(0...3)))
        let units = videoBitRate >= 1_000_000 ? "Mbps" : "Kbps"
        let rate = videoBitRate / (videoBitRate >= 1_000_000 ? 1_000_000 : 1_000)
        let value = rate.formatted(.number.precision(.fractionLength(0...2)))
        return [
            ("分辨率", width > 0 && height > 0 ? "\(width) × \(height)" : "—"),
            ("帧率", frameRate > 0 ? "\(fps) fps" : "—"),
            ("文件大小", size ?? "—"),
            ("时长", timeDisplay),
            ("文件格式", container),
            ("视频编码", videoCodec),
            ("音频编码", audioCodec),
            ("视频码率", videoBitRate > 0 ? "\(value) \(units)" : "—"),
            ("动态范围", dynamicRange)
        ]
    }

    private var timeDisplay: String {
        let clock = MovieClock(duration: duration)
        return clock.seconds > 0 ? clock.total : "—"
    }

    static func load(url: URL) async -> MovieMetadata {
        var result = MovieMetadata()
        if !url.pathExtension.isEmpty { result.container = url.pathExtension.uppercased() }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            result.fileSize = Int64(size)
        }

        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            result.duration = max(0, duration.seconds)
        }
        guard !Task.isCancelled,
              let track = (try? await asset.loadTracks(withMediaType: .video))?.first else { return result }
        let format = (try? await track.load(.formatDescriptions))?.first
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        var size = (try? await track.load(.naturalSize)) ?? .zero
        if let format {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if dimensions.width > 0 && dimensions.height > 0 {
                size = CGSize(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
            }
            result.videoCodec = codecName(format)
        }
        // Phone recordings can store portrait footage in a landscape video track.
        let rotated = CGRect(origin: .zero, size: size).applying(transform).standardized
        if let width = Int(exactly: rotated.width.rounded()),
           let height = Int(exactly: rotated.height.rounded()) {
            result.width = width
            result.height = height
        }
        if let fps = try? await track.load(.nominalFrameRate), fps.isFinite {
            result.frameRate = Double(fps)
        }
        if let rate = try? await track.load(.estimatedDataRate), rate.isFinite {
            result.videoBitRate = Double(rate)
        }
        let flags = (try? await track.load(.mediaCharacteristics)) ?? []
        result.dynamicRange = rangeName(format, hdr: flags.contains(.containsHDRVideo))

        guard !Task.isCancelled else { return result }
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio) {
            if let audio = audioTracks.first {
                if let description = (try? await audio.load(.formatDescriptions))?.first {
                    result.audioCodec = codecName(description)
                }
            } else {
                result.audioCodec = "无音轨"
            }
        }
        return result
    }

    private static func fourCC(_ format: CMFormatDescription) -> String {
        let code = CMFormatDescriptionGetMediaSubType(format).bigEndian
        return withUnsafeBytes(of: code) { bytes in
            guard bytes.allSatisfy({ (32...126).contains($0) }) else { return "—" }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func codecName(_ format: CMFormatDescription) -> String {
        let name = fourCC(format)
        switch name {
        case "avc1", "avc3", "dva1", "dvav": return "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe", "hvc2", "lhv1": return "HEVC"
        case "av01", "dav1": return "AV1"
        case "mp4v": return "MPEG-4"
        case "vp09": return "VP9"
        case "apco", "apcs", "apcn", "apch", "ap4h", "ap4x": return "ProRes"
        case "aac", "mp4a", "aach", "aacp", "aacl", "aace": return "AAC"
        case "ac-3": return "AC-3"
        case "ec-3": return "E-AC-3"
        case ".mp3": return "MP3"
        case "lpcm": return "PCM"
        case "opus": return "Opus"
        default: return name.isEmpty ? "—" : name.uppercased()
        }
    }

    private static func rangeName(_ format: CMFormatDescription?, hdr: Bool) -> String {
        guard let format else { return hdr ? "HDR" : "—" }
        // A Dolby Vision base layer may itself be HLG or PQ. Check its config first.
        let atoms = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any]
        if ["dvh1", "dvhe", "dva1", "dvav", "dav1"].contains(fourCC(format))
            || ["dvcC", "dvvC", "dvwC"].contains(where: { atoms?[$0] != nil }) {
            return "Dolby Vision"
        }
        let transfer = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String
        if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return "HLG" }
        if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
            let primaries = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
            ) as? String
            return primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
                ? "HDR10 (PQ)" : "HDR (PQ)"
        }
        return hdr ? "HDR" : "SDR"
    }
}
