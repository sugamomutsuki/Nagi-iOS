import Foundation

@main
struct SubtitleChecks {
    static func main() throws {
        try checkSubtitleParser()
        try checkLimits()
        let sample = """
        00:00.000 --> 00:03.000 align:start
        A --> B
        -->
        00:01 --> 右边
        再见

        00:03.000 --> 00:04.000
        Next
        """
        for ext in ["vtt", "srt"] {
            let script = try SubtitleScript.parse(data: Data(sample.utf8), extension: ext)
            precondition(script.text(at: 2) == "A --> B\n-->\n00:01 --> 右边\n再见")
            precondition(script.text(at: 3) == "Next")
        }

        // A persistent watermark, many expired cues, and more simultaneous
        // captions than the display limit. Compare forward and backward seeks.
        var text = "00:00:00 --> 04:00:00\nWatermark\n\n"
        func stamp(_ seconds: Int) -> String {
            "\(seconds / 3600):\((seconds / 60) % 60):\(seconds % 60)"
        }
        for start in 1...10_000 {
            let end = start + (start % 20)
            text += "\(stamp(start)) --> \(stamp(end + 1))\n\(start)\n\n"
        }
        for index in 1...15 {
            text += "03:00:00 --> 03:00:05\nExtra \(index)\n\n"
        }
        let script = try SubtitleScript.parse(data: Data(text.utf8), extension: "srt")
        precondition(script.cues.count == 10_016)
        for time in [0.0, 10_800, 10_805, 1.5, 9_980, 54, 14_400, 10_020, 5_100, 10_000] {
            let expected = script.cues.filter { $0.start <= time && time < $0.end }
                .suffix(12).map(\.text).joined(separator: "\n")
            precondition(script.text(at: time) == (expected.isEmpty ? nil : expected))
        }
        print("Verified subtitle formats, read limit, arrows, overlap and seeking")
    }

    private static func checkLimits() throws {
        let manager = FileManager.default
        let url = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(SubtitleScript.byteLimit))
        let count = try SubtitleScript.readData(from: url).count
        precondition(count == SubtitleScript.byteLimit)
        try file.truncate(atOffset: UInt64(SubtitleScript.byteLimit + 1))
        do {
            _ = try SubtitleScript.readData(from: url)
            preconditionFailure("Accepted more than 16 MiB")
        } catch SubtitleReadError.oversized {}
    }
}
