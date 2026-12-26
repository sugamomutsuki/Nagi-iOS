import Foundation
import CoreFoundation

struct SubtitleCue: Sendable {
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleReadError: LocalizedError {
    case oversized, invalid

    var errorDescription: String? {
        switch self {
        case .oversized: "字幕文件过大，请选择不超过 16 MB 的文本字幕。"
        case .invalid: "未找到可用字幕，请检查文件格式、时间码或字符编码。"
        }
    }
}

struct SubtitleScript: Sendable {
    static let byteLimit = 16 * 1024 * 1024
    let cues: [SubtitleCue]
    // Store each subtree's maximum end time at its midpoint. A long-running
    // caption then keeps only its own search path alive, not the entire prefix.
    private let subtreeEnd: [Double]

    private init(_ entries: [SubtitleCue]) {
        let sorted = entries.sorted { $0.start < $1.start }
        var ends = Array(repeating: 0.0, count: sorted.count)
        func build(_ low: Int, _ high: Int) -> Double {
            guard low < high else { return 0 }
            let mid = (low + high) / 2
            let end = max(sorted[mid].end, build(low, mid), build(mid + 1, high))
            ends[mid] = end
            return end
        }
        _ = build(0, sorted.count)
        subtreeEnd = ends
        cues = sorted
    }

    func text(at seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        var active = [String]()
        func collect(_ low: Int, _ high: Int) {
            guard low < high, active.count < 12, cues[low].start <= seconds else { return }
            let mid = (low + high) / 2
            guard subtreeEnd[mid] > seconds else { return }
            if cues[mid].start <= seconds {
                collect(mid + 1, high)
                if active.count < 12, cues[mid].end > seconds { active.append(cues[mid].text) }
            }
            collect(low, mid)
        }
        collect(0, cues.count)
        return active.isEmpty ? nil : active.reversed().joined(separator: "\n")
    }

    // File providers may omit the size or report a stale value. Check the
    // actual bytes, reading at most one beyond the limit to distinguish EOF.
    static func readData(from url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let remaining = byteLimit - data.count
            let count = min(64 * 1024, remaining + 1)
            guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { return data }
            guard chunk.count <= remaining else { throw SubtitleReadError.oversized }
            data.append(chunk)
        }
    }

    static func parse(data: Data, `extension` ext: String) throws -> SubtitleScript {
        guard data.count <= byteLimit else { throw SubtitleReadError.oversized }
        guard let content = decode(data), !content.contains("\0") else { throw SubtitleReadError.invalid }
        let lines = content.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var reader = SubtitleReader()
        let isASS: Bool
        switch ext.lowercased() {
        case "srt", "vtt": isASS = false
        case "ass", "ssa": isASS = true
        default: throw SubtitleReadError.invalid
        }
        // Stream individual lines rather than allocating an array for every empty line.
        var rejected = false
        lines.enumerateLines { line, stop in
            if line.utf8.count > 65_536 || reader.cues.count > 150_000 {
                rejected = true
                stop = true
                return
            }
            if isASS { reader.assLine(line) }
            else { reader.timedLine(line) }
        }
        if rejected { throw SubtitleReadError.oversized }
        reader.finishCue()
        guard !reader.cues.isEmpty else { throw SubtitleReadError.invalid }
        return SubtitleScript(reader.cues)
    }

    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) {
            return String(data: data, encoding: .utf32)
        }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        // Detect BOM-less UTF-16 from the ASCII timestamps and separators.
        let sample = data.prefix(256)
        if sample.contains(0) {
            var even = 0, odd = 0
            for (index, value) in sample.enumerated() where value == 0 {
                if index.isMultiple(of: 2) { even += 1 } else { odd += 1 }
            }
            return String(data: data, encoding: odd > even ? .utf16LittleEndian : .utf16BigEndian)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        return String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gb)))
    }
}

private struct SubtitleReader {
    var cues = [SubtitleCue]()
    private var time: (start: Double, end: Double)?
    private var body = [String]()
    private var startColumn = 1, endColumn = 2, textColumn = 9

    static func seconds(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let minutes = Int(parts[parts.count - 2]), minutes >= 0, minutes < 60,
              let seconds = Double(parts[parts.count - 1].replacingOccurrences(of: ",", with: ".")),
              seconds.isFinite, seconds >= 0, seconds < 60 else { return nil }
        let hours: Int? = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, hours >= 0, hours < 100_000 else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    mutating func timedLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { finishCue(); return }
        // An arrow in dialogue is plain text. VTT settings may follow the end time.
        if let arrow = trimmed.range(of: "-->"),
           let start = Self.seconds(String(trimmed[..<arrow.lowerBound])),
           let ending = trimmed[arrow.upperBound...].split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first,
           let end = Self.seconds(String(ending)) {
            finishCue()
            guard end > start else { return }
            time = (start, end)
        } else if time != nil && body.count < 64 {
            body.append(trimmed)
        }
    }

    mutating func finishCue() {
        guard let time else { return }
        let text = Self.clean(body.joined(separator: "\n"))
        if !text.isEmpty { cues.append(SubtitleCue(start: time.start, end: time.end, text: text)) }
        self.time = nil
        body.removeAll(keepingCapacity: true)
    }

    mutating func assLine(_ line: String) {
        guard let colon = line.firstIndex(of: ":") else { return }
        let value = line[line.index(after: colon)...]
        switch line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() {
        case "format":
            let fields = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if let start = fields.firstIndex(of: "start"), let end = fields.firstIndex(of: "end"),
               let text = fields.firstIndex(of: "text"), text > max(start, end) {
                (startColumn, endColumn, textColumn) = (start, end, text)
            }
        case "dialogue":
            // Split just the metadata columns so commas in the dialogue remain intact.
            let fields = value.split(separator: ",", maxSplits: textColumn, omittingEmptySubsequences: false)
            guard fields.count > textColumn,
                  let start = Self.seconds(String(fields[startColumn])),
                  let end = Self.seconds(String(fields[endColumn])), end > start else { return }
            let text = Self.clean(Self.withoutDrawings(fields[textColumn]))
                .replacingOccurrences(of: #"\N"#, with: "\n")
                .replacingOccurrences(of: #"\n"#, with: "\n")
                .replacingOccurrences(of: #"\h"#, with: "\u{00a0}")
            if text.contains(where: { !$0.isWhitespace }) {
                cues.append(SubtitleCue(start: start, end: end, text: text))
            }
        default: break
        }
    }

    // Drawing mode spans override blocks but never carries into another dialogue.
    // Read the switches before clean() strips the formatting and leaves raw coordinates.
    private static func withoutDrawings(_ source: Substring) -> String {
        guard source.contains(#"\p"#) || source.contains(#"\P"#) else { return String(source) }
        var tail = source
        var drawing = false
        var text = ""
        while let open = tail.firstIndex(of: "{"), let close = tail[open...].firstIndex(of: "}") {
            if !drawing { text.append(contentsOf: tail[..<open]) }
            let block = tail[tail.index(after: open)..<close]
            for tag in block.split(separator: "\\", omittingEmptySubsequences: false).dropFirst() {
                // Only a numeric \p is a drawing switch. \pos and \pbo do not change it.
                if tag.first == "r" {
                    drawing = false
                } else if tag.first == "p" || tag.first == "P",
                          let scale = Int(tag.dropFirst().trimmingCharacters(in: .whitespaces)) {
                    drawing = scale > 0
                }
            }
            tail = tail[tail.index(after: close)...]
        }
        if !drawing { text.append(contentsOf: tail) }
        return text
    }

    private static let tags = try? NSRegularExpression(pattern: #"\{\\[^{}]*\}|</?[a-zA-Z0-9][^<>]*>"#)

    private static func clean(_ source: String) -> String {
        var text = source
        if let tags, source.contains("{") || source.contains("<") {
            text = tags.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: "")
        }
        if text.contains("&") {
            for (entity, value) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&quot;", "\""),
                                    ("&apos;", "'"), ("&#39;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: entity, with: value)
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if os(macOS) || (DEBUG && targetEnvironment(simulator))
func checkSubtitleParser() throws {
    let srt = "\u{feff}1\r\n00:00:01,250 --> 00:00:05,000\r\n<i>你好</i>\r\n\r\n2\r\n00:00:02,000 --> 00:00:03,000\r\nHello"
    let script = try SubtitleScript.parse(data: Data(srt.utf8), extension: "SRT")
    guard script.text(at: 1.249) == nil, script.text(at: 1.25) == "你好", script.text(at: 4) == "你好",
          script.text(at: 2) == "你好\nHello", script.text(at: 5) == nil else { throw SubtitleReadError.invalid }

    let vtt = "WEBVTT\n\n1\n00:01.000 --> 00:03.500 align:start\n<v Tom>Hi &amp; bye</v>"
    guard let bytes = vtt.data(using: .utf16),
          try SubtitleScript.parse(data: bytes, extension: "vtt").text(at: 2) == "Hi & bye" else {
        throw SubtitleReadError.invalid
    }
    let ass = #"""
    [Events]
    Format: Layer, Start, End, Text
    Dialogue: 0,0:00:00.10,0:00:02.00,{\an8}早安\NGood morning, Nagi
    Dialogue: 0,0:00:00.10,0:00:04.00,{\an7\p1}m 0 0 l 10 20{\pbo3\pos(10,20)} l 30 40
    Dialogue: 0,0:00:04.00,0:00:05.00,{\pos(20,30)\pbo5}第 2 集{\p2\bord0}m 0 1{\c&HFFF&} l 1 2{\p0}\NEpisode 2
    Dialogue: 0,0:00:05.00,0:00:06.00,{\p1}m 1 2{\rDefault}再见{\p1}m 3 4{\p0}！
    """#
    for ext in ["ass", "ssa"] {
        let parsed = try SubtitleScript.parse(data: Data(ass.utf8), extension: ext)
        guard parsed.text(at: 0.1) == "早安\nGood morning, Nagi", parsed.text(at: 3) == nil,
              parsed.text(at: 4) == "第 2 集\nEpisode 2", parsed.text(at: 5) == "再见！" else {
            throw SubtitleReadError.invalid
        }
    }
    let bad = Data("00:90:00,000 --> 00:00:01,000\nBad".utf8)
    guard (try? SubtitleScript.parse(data: bad, extension: "srt")) == nil else { throw SubtitleReadError.invalid }
    var chinese = Data("00:00:00,000 --> 00:00:01,000\n".utf8)
    chinese.append(contentsOf: [0xc4, 0xe3, 0xba, 0xc3])
    guard try SubtitleScript.parse(data: chinese, extension: "srt").text(at: 0) == "你好" else {
        throw SubtitleReadError.invalid
    }
}
#endif
