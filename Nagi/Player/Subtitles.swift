import Foundation
import Combine
import CryptoKit
import AVFoundation

private struct SubtitlePreference: Codable {
    var primary: String
    var secondary: String?
    var delay: Double
}

struct SubtitleStyle: Equatable, Codable, Sendable {
    enum Ink: String, CaseIterable, Codable, Sendable {
        case white = "白色", warm = "浅黄", blue = "浅蓝", green = "浅绿"
    }
    var ink = Ink.white
    var outline = true
    var size = 1.0
    var lift = 0.06
    var includeInPNG = false
}

private enum SubtitleFiles {
    static let formats: Set<String> = ["srt", "vtt", "ass", "ssa"]

    struct File: Sendable {
        let url: URL
        let imported: Bool
        var id: String { (imported ? "import/" : "file/") + url.lastPathComponent }
        var base: String { url.deletingPathExtension().lastPathComponent }
    }

    static func folder(_ key: String) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("Subtitles", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    static func discover(_ movie: Movie, key: String) async -> [File] {
        let stem = movie.name.lowercased()
        func list(_ directory: URL, imported: Bool) -> [File] {
            var result: [File] = []
            NSFileCoordinator().coordinate(readingItemAt: directory, options: .withoutChanges, error: nil) { url in
                let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                        options: [.skipsHiddenFiles])
                for file in files ?? [] where formats.contains(file.pathExtension.lowercased()) {
                    let candidate = File(url: file, imported: imported)
                    let base = candidate.base.lowercased()
                    guard imported || base == stem || base.hasPrefix(stem + ".") else { continue }
                    let flags = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    if flags?.isRegularFile == true, flags?.isSymbolicLink != true {
                        result.append(File(url: directory.appendingPathComponent(file.lastPathComponent), imported: imported))
                    }
                }
            }
            return result
        }
        let siblings = list(movie.url.deletingLastPathComponent(), imported: false)
        let local = folder(key)
        let prior = FileManager.default.fileExists(atPath: local.path) ? list(local, imported: true) : []
        let ordered = siblings.sorted {
            func priority(_ file: File) -> Int {
                if file.base.lowercased() == stem { return 0 }
                let lang = file.base.lowercased().dropFirst(stem.count + 1)
                if lang.hasPrefix("zh") || lang.hasPrefix("chs") || lang.hasPrefix("chi") { return 1 }
                return 2
            }
            let a = priority($0), b = priority($1)
            return a == b ? $0.id < $1.id : a < b
        }
        return ordered + prior.sorted { $0.id < $1.id }
    }

    // The picker grants temporary access. Keep only a validated subtitle copy in
    // Application Support, never in Documents or in the mounted source folder.
    static func read(_ url: URL, importingFor key: String? = nil) async throws -> SubtitleScript {
        let ext = url.pathExtension.lowercased()
        guard formats.contains(ext) else { throw Failure.format }
        let scoped = key != nil && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error>?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { actual in
            result = Result {
                let metadata = try actual.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { throw Failure.format }
                guard (metadata.fileSize ?? 0) <= 16 * 1024 * 1024 else { throw Failure.large }
                return try Data(contentsOf: actual)
            }
        }
        if let error { throw error }
        guard let result else { throw Failure.unreadable }
        let data = try result.get()
        try Task.checkCancellation()
        let script = try SubtitleScript.parse(data: data, extension: ext)
        try Task.checkCancellation()
        if let key {
            let destination = folder(key)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try data.write(to: destination.appendingPathComponent(url.lastPathComponent), options: .atomic)
        }
        return script
    }

    enum Failure: LocalizedError {
        case large, format, unreadable
        var errorDescription: String? {
            switch self {
            case .large: "字幕文件不能超过 16 MB。"
            case .format: "请选择 SRT、VTT、ASS 或 SSA 字幕文件。"
            case .unreadable: "无法读取字幕文件。"
            }
        }
    }
}

@MainActor
final class SubtitleController: NSObject, ObservableObject {
    struct Track: Identifiable {
        let id: String
        let title: String
        let detail: String
        let url: URL?
        let native: AVMediaSelectionOption?

        fileprivate init(_ file: SubtitleFiles.File, movie: Movie) {
            id = file.id
            url = file.url
            native = nil
            let name = file.base
            let variant = file.imported ? name : String(name.dropFirst(movie.name.count + 1))
            let languages = ["zh":"中文", "zh-cn":"简体中文", "zh-hans":"简体中文", "chs":"简体中文",
                             "zh-tw":"繁體中文", "zh-hant":"繁體中文", "cht":"繁體中文", "ja":"日本語",
                             "jp":"日本語", "jpn":"日本語", "en":"English", "eng":"English", "ko":"한국어"]
            title = languages[variant.lowercased()] ?? (variant.isEmpty ? "同名字幕" : variant)
            detail = (file.imported ? "导入" : "外挂") + " · " + file.url.pathExtension.uppercased()
        }
        fileprivate init(index: Int, option: AVMediaSelectionOption) {
            id = "track/\(index)/\(option.extendedLanguageTag ?? "")"
            title = option.displayName
            detail = "内嵌 · \(index + 1)"
            native = option
            url = nil
        }
    }

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var primary = ""
    @Published private(set) var secondary: String?
    @Published private(set) var loading = false
    @Published var errorText: String?
    @Published var isPickingFile = false
    @Published var delay = 0.0 { didSet { if !loading { save() } } }
    @Published var style: SubtitleStyle = {
        guard let data = UserDefaults.standard.data(forKey: "subtitle.style"),
              let style = try? JSONDecoder().decode(SubtitleStyle.self, from: data) else { return SubtitleStyle() }
        return style
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(style), forKey: "subtitle.style") }
    }

    private weak var item: AVPlayerItem?
    private var movie: Movie?
    private var key = ""
    private var group: AVMediaSelectionGroup?
    private var output: AVPlayerItemLegibleOutput?
    private var task: Task<Void, Never>?
    private var scripts: [String: SubtitleScript] = [:]
    // Sample changes, including empty strings, cover the ±5 second subtitle delay window.
    @Published private var embedded: [(time: Double, text: String)] = []

    var isEnabled: Bool { !primary.isEmpty }
    private var preferenceKey: String { "subtitle.movie." + key }

    func attach(to item: AVPlayerItem, movie: Movie) {
        detach()
        self.item = item
        self.movie = movie
        key = SHA256.hash(data: Data(movie.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = self.key
        loading = true
        delay = 0
        task = Task { [weak self] in
            async let files = SubtitleFiles.discover(movie, key: key)
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            var options = await files.map { Track($0, movie: movie) }
            guard let self, !Task.isCancelled, self.item === item else { return }
            self.group = group
            if let group {
                for (index, option) in group.options.enumerated() where option.isPlayable {
                    options.append(Track(index: index, option: option))
                }
                let tap = AVPlayerItemLegibleOutput()
                tap.suppressesPlayerRendering = true
                tap.advanceIntervalForDelegateInvocation = 5
                tap.setDelegate(self, queue: .main)
                self.output = tap
                item.add(tap)
            }
            self.tracks = options
            let stored = UserDefaults.standard.data(forKey: self.preferenceKey)
                .flatMap { try? JSONDecoder().decode(SubtitlePreference.self, from: $0) }
            let primary = stored?.primary ?? options.first?.id ?? ""
            self.delay = stored?.delay ?? 0
            self.select(primary, second: stored?.secondary, remember: false)
        }
    }

    func detach() {
        task?.cancel()
        task = nil
        output?.setDelegate(nil, queue: nil)
        if let output { item?.remove(output) }
        output = nil
        item = nil
        movie = nil
        group = nil
        key = ""
        tracks = []
        primary = ""
        secondary = nil
        scripts.removeAll()
        embedded.removeAll()
        loading = false
        errorText = nil
        isPickingFile = false
    }

    func importFile(_ file: URL) {
        guard let movie else { return }
        let key = self.key
        let destination = SubtitleFiles.folder(key).appendingPathComponent(file.lastPathComponent)
        let imported = SubtitleFiles.File(url: destination, imported: true)
        task?.cancel()
        loading = true
        errorText = nil
        task = Task { [weak self] in
            do {
                let script = try await SubtitleFiles.read(file, importingFor: key)
                guard !Task.isCancelled, let self, self.key == key else { return }
                self.tracks.removeAll { $0.id == imported.id }
                self.tracks.append(Track(imported, movie: movie))
                self.scripts[imported.id] = script
                self.select(imported.id)
            } catch {
                guard !Task.isCancelled else { return }
                self?.loading = false
                self?.errorText = error.localizedDescription
            }
        }
    }

    func select(_ id: String, second: String? = nil, remember: Bool = true) {
        task?.cancel()
        errorText = nil
        let first = tracks.first { $0.id == id }
        let other = tracks.first { $0.id == second && $0.url != nil && $0.id != id && first != nil }
        let selected = [first, other].compactMap { $0 }
        if primary != id || !remember {
            embedded.removeAll()
            if let group { item?.select(first?.native, in: group) }
        }
        primary = first?.id ?? ""
        secondary = other?.id
        scripts = scripts.filter { key, _ in selected.contains { $0.id == key } }
        let missing = selected.filter { $0.url != nil && scripts[$0.id] == nil }
        loading = !missing.isEmpty
        if remember && !loading { save() }
        guard loading else { return }
        task = Task { [weak self] in
            for track in missing {
                guard let url = track.url else { continue }
                do {
                    let script = try await SubtitleFiles.read(url)
                    guard let self, !Task.isCancelled else { return }
                    self.scripts[track.id] = script
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.errorText = error.localizedDescription
                    if track.id == self.primary {
                        self.primary = ""
                        self.secondary = nil
                        break
                    }
                    self.secondary = nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.loading = false
            if remember && self.errorText == nil { self.save() }
        }
    }

    private func save() {
        guard movie != nil else { return }
        let value = SubtitlePreference(primary: primary, secondary: secondary, delay: delay)
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: preferenceKey)
    }

    func display(at seconds: Double) -> SubtitleSnapshot? {
        guard isEnabled, seconds.isFinite else { return nil }
        let time = seconds - delay
        var lines: [String] = []
        if let script = scripts[primary] {
            if let line = script.text(at: time) { lines.append(line) }
        } else if let sample = embedded.last(where: { $0.time <= time }), !sample.text.isEmpty {
            lines.append(sample.text)
        }
        if let secondary, let line = scripts[secondary]?.text(at: time) { lines.append(line) }
        guard !lines.isEmpty else { return nil }
        return SubtitleSnapshot(text: lines.joined(separator: "\n"), style: style)
    }

    func snapshot(at seconds: Double) -> SubtitleSnapshot? {
        style.includeInPNG ? display(at: seconds) : nil
    }
}

extension SubtitleController: AVPlayerItemLegibleOutputPushDelegate {
    // The delegate queue is main. Keep AVFoundation's clock, including discontinuities after a seek.
    nonisolated func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                                  didOutputAttributedStrings strings: [NSAttributedString],
                                  nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n")
        MainActor.assumeIsolated {
            guard self.output === output, itemTime.isNumeric else { return }
            let time = itemTime.seconds
            embedded.removeAll { $0.time >= time }
            embedded.append((time, text))
            if embedded.count > 256 { embedded.removeFirst(embedded.count - 256) }
        }
    }

    nonisolated func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        MainActor.assumeIsolated {
            if self.output === output { embedded.removeAll() }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
@MainActor
func checkSubtitles(_ controller: SubtitleController, item: AVPlayerItem, movie: Movie) async throws {
    enum Failure: Error { case timeout, match, content, persisted, disabled, imported }
    func settle() async throws {
        for _ in 0..<100 {
            if !controller.loading { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.timeout
    }
    try checkSubtitleParser()
    let stem = movie.url.deletingPathExtension()
    let chinese = stem.appendingPathExtension("zh.srt")
    let japanese = stem.appendingPathExtension("ja.vtt")
    let other = stem.appendingPathExtension("sample.srt")
    let key = SHA256.hash(data: Data(movie.id.utf8)).map { String(format: "%02x", $0) }.joined()
    let initial = controller.style
    defer {
        controller.detach()
        controller.style = initial
        UserDefaults.standard.removeObject(forKey: "subtitle.movie." + key)
        for url in [chinese, japanese, other, SubtitleFiles.folder(key)] {
            try? FileManager.default.removeItem(at: url)
        }
    }
    try "1\n00:00:01,000 --> 00:00:03,000\n你好".write(to: chinese, atomically: true, encoding: .utf8)
    try "WEBVTT\n\n00:01.000 --> 00:03.000\nこんにちは".write(to: japanese, atomically: true, encoding: .utf8)
    controller.attach(to: item, movie: movie)
    try await settle()
    guard let second = controller.tracks.first(where: { $0.url?.lastPathComponent == japanese.lastPathComponent }),
          controller.display(at: 1.1)?.text == "你好", controller.snapshot(at: 1.1) == nil else { throw Failure.match }
    controller.select(controller.primary, second: second.id)
    try await settle()
    controller.style.includeInPNG = true
    controller.delay = 0.5
    guard controller.snapshot(at: 1.1) == nil, controller.snapshot(at: 2)?.text == "你好\nこんにちは" else {
        throw Failure.content
    }
    controller.attach(to: item, movie: movie)
    try await settle()
    guard controller.secondary == second.id, controller.delay == 0.5,
          controller.display(at: 2)?.text == "你好\nこんにちは" else { throw Failure.persisted }
    controller.select("")
    controller.attach(to: item, movie: movie)
    try await settle()
    guard !controller.isEnabled else { throw Failure.disabled }
    try "1\n00:00:00,000 --> 00:00:04,000\nImported".write(to: other, atomically: true, encoding: .utf8)
    controller.importFile(other)
    try await settle()
    try FileManager.default.removeItem(at: other)
    controller.attach(to: item, movie: movie)
    try await settle()
    guard controller.snapshot(at: 2)?.text == "Imported" else { throw Failure.imported }
}
#endif
