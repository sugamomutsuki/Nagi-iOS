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
    static let languages = [
        "zh": "中文", "chi": "中文", "zho": "中文", "zh-cn": "简体中文", "zh-hans": "简体中文",
        "chs": "简体中文", "zh-tw": "繁體中文", "zh-hant": "繁體中文", "cht": "繁體中文",
        "ja": "日本語", "jp": "日本語", "jpn": "日本語", "en": "English", "eng": "English", "ko": "한국어"
    ]
    private static let variants: Set<String> = [
        "简体", "繁体", "繁體", "简中", "繁中", "中文", "简体中文", "繁體中文", "繁体中文",
        "日语", "日文", "日本語", "英语", "英文", "双语", "中英", "中日",
        "sdh", "cc", "forced", "default", "signs", "foreign", "full", "hi", "简", "繁"
    ]

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func key(for movie: Movie) -> String {
        // The same file can be reached through more than one mount. A replacement
        // at that path must not inherit the previous movie's tracks or delay.
        let stamp = movie.modified.timeIntervalSinceReferenceDate.bitPattern
        return digest("v2\0\(movie.storageID)\0\(movie.size)\0\(stamp)")
    }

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

    static func removeImport(_ url: URL, key: String) throws {
        // A missing movie can be on a disconnected mount. Only ever remove
        // the individual copy the user chose in the current movie's folder.
        let directory = folder(key)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        guard !key.isEmpty, copy.standardizedFileURL == url.standardizedFileURL,
              formats.contains(copy.pathExtension.lowercased()) else { throw Failure.format }
        for parent in [directory.deletingLastPathComponent(), directory] {
            let flags = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard flags.isDirectory == true, flags.isSymbolicLink == false else { throw Failure.format }
        }
        let flags = try copy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink == false else { throw Failure.format }
        try FileManager.default.removeItem(at: copy)
    }

    // Strip only subtitle qualifiers. A longer sibling movie name takes precedence,
    // even when its final component could itself be a language (e.g. Movie.en.mp4).
    private static func matches(_ base: String, stem: String, titles: Set<String>) -> Bool {
        if base == stem { return true }
        guard base.hasPrefix(stem + ".") else { return false }
        var prefix = base
        while prefix != stem {
            guard !titles.contains(prefix), let dot = prefix.lastIndex(of: ".") else { return false }
            let tag = String(prefix[prefix.index(after: dot)...]).replacingOccurrences(of: "_", with: "-")
            guard languages[tag] != nil || variants.contains(tag)
                    || tag.range(of: #"^[a-z]{2,3}(-[a-z]{2,4}){0,2}$"#, options: .regularExpression) != nil
            else { return false }
            prefix.removeSubrange(dot...)
        }
        return true
    }

    static func discover(_ movie: Movie, key: String) async -> [File] {
        let stem = movie.name.lowercased()
        // Only history entries verified against this file's size and timestamp qualify.
        // Preserve the most recent selection and merge copies from all verified mounts.
        for id in movie.migratableSubtitleIDs {
            if Task.isCancelled { return [] }
            do { try migrate(from: digest(id), to: key) }
            catch { break } // Leave the old data intact for another attempt.
        }
        func list(_ directory: URL, imported: Bool) -> [File] {
            var result: [File] = []
            NSFileCoordinator().coordinate(readingItemAt: directory, options: .withoutChanges, error: nil) { url in
                guard let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                               options: [.skipsHiddenFiles]) else { return }
                let titles = Set(files.compactMap { file -> String? in
                    guard !imported, file.lastPathComponent.lowercased().hasPrefix(stem + "."),
                          !formats.contains(file.pathExtension.lowercased()),
                          Movie.isVideoURL(file) else { return nil }
                    return file.deletingPathExtension().lastPathComponent.lowercased()
                })
                for file in files where formats.contains(file.pathExtension.lowercased()) {
                    let candidate = File(url: file, imported: imported)
                    let base = candidate.base.lowercased()
                    guard imported || matches(base, stem: stem, titles: titles) else { continue }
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
                if ["zh", "chs", "cht", "chi", "中", "简", "繁"].contains(where: { lang.hasPrefix($0) }) { return 1 }
                return 2
            }
            let a = priority($0), b = priority($1)
            return a == b ? $0.id < $1.id : a < b
        }
        return ordered + prior.sorted { $0.id < $1.id }
    }

    private static func store(_ data: Data, named source: URL, for key: String) throws -> File {
        let directory = folder(key)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let name = index == 1 ? source.lastPathComponent : "\(stem) \(index).\(ext)"
            let destination = directory.appendingPathComponent(name)
            if !manager.fileExists(atPath: destination.path) {
                // Never replace a different import, even if another writer raced us.
                try data.write(to: destination, options: .withoutOverwriting)
                return File(url: destination, imported: true)
            }
            let info = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            if info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == data.count,
               try SubtitleScript.readData(from: destination) == data {
                return File(url: destination, imported: true)
            }
            index += 1
        }
    }

    private static func migrate(from oldKey: String, to key: String) throws {
        let manager = FileManager.default
        let defaults = UserDefaults.standard
        let oldFolder = folder(oldKey)
        let oldPreference = "subtitle.movie." + oldKey
        let preference = "subtitle.movie." + key
        var renamed: [String: String] = [:]
        let hasFolder = manager.fileExists(atPath: oldFolder.path)
        if hasFolder {
            let contents = try manager.contentsOfDirectory(at: oldFolder, includingPropertiesForKeys: nil)
            for source in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      (info.fileSize ?? 0) <= SubtitleScript.byteLimit, formats.contains(source.pathExtension.lowercased())
                else { throw Failure.format }
                let stored = try store(SubtitleScript.readData(from: source), named: source, for: key)
                renamed[File(url: source, imported: true).id] = stored.id
            }
        }
        if defaults.data(forKey: preference) == nil, let data = defaults.data(forKey: oldPreference) {
            var value = try JSONDecoder().decode(SubtitlePreference.self, from: data)
            value.primary = renamed[value.primary] ?? value.primary
            value.secondary = value.secondary.map { renamed[$0] ?? $0 }
            defaults.set(try JSONEncoder().encode(value), forKey: preference)
        }
        // Retire the path-only data only after the new copies and preference are in place.
        if hasFolder { try manager.removeItem(at: oldFolder) }
        defaults.removeObject(forKey: oldPreference)
    }

    // The picker grants temporary access. Keep only a validated subtitle copy in
    // Application Support, never in Documents or in the mounted source folder.
    static func read(_ url: URL, importingFor key: String? = nil) async throws -> (SubtitleScript, File) {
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
                guard (metadata.fileSize ?? 0) <= SubtitleScript.byteLimit else { throw Failure.large }
                return try SubtitleScript.readData(from: actual)
            }
        }
        if let error { throw error }
        guard let result else { throw Failure.unreadable }
        let data = try result.get()
        try Task.checkCancellation()
        let script = try SubtitleScript.parse(data: data, extension: ext)
        try Task.checkCancellation()
        if let key { return (script, try store(data, named: url, for: key)) }
        return (script, File(url: url, imported: false))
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
        var isImported: Bool { id.hasPrefix("import/") }

        fileprivate init(_ file: SubtitleFiles.File, movie: Movie) {
            id = file.id
            url = file.url
            native = nil
            let name = file.base
            let variant = file.imported ? name : String(name.dropFirst(movie.name.count + 1))
            let tag = variant.lowercased().replacingOccurrences(of: "_", with: "-")
            title = SubtitleFiles.languages[tag] ?? (variant.isEmpty ? "同名字幕" : variant)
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
        key = SubtitleFiles.key(for: movie)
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
        task?.cancel()
        loading = true
        errorText = nil
        task = Task { [weak self] in
            do {
                let (script, imported) = try await SubtitleFiles.read(file, importingFor: key)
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

    func removeImport(_ track: Track) {
        guard !loading, movie != nil, track.isImported, let url = track.url,
              tracks.contains(where: { $0.id == track.id && $0.url == url }) else { return }
        do {
            try SubtitleFiles.removeImport(url, key: key)
        } catch {
            errorText = "无法移除字幕副本，请重试。"
            return
        }
        errorText = nil
        tracks.removeAll { $0.id == track.id }
        scripts.removeValue(forKey: track.id)
        if primary == track.id {
            select(secondary ?? "")
        } else if secondary == track.id {
            select(primary)
        } else if let data = UserDefaults.standard.data(forKey: preferenceKey),
                  let stored = try? JSONDecoder().decode(SubtitlePreference.self, from: data),
                  stored.primary == track.id || stored.secondary == track.id {
            // A failed load can leave the old preference while the track is off.
            save()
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
                    let (script, _) = try await SubtitleFiles.read(url)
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
    enum Failure: Error { case timeout, match, content, persisted, disabled, imported, collision, identity, migration }
    func settle() async throws {
        for _ in 0..<250 {
            if !controller.loading { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.timeout
    }
    try checkSubtitleParser()
    let stem = movie.url.deletingPathExtension()
    let chinese = stem.appendingPathExtension("zh.srt")
    let japanese = stem.appendingPathExtension("ja.vtt")
    let english = stem.appendingPathExtension("en-US.srt")
    let sequel = stem.appendingPathExtension("2.zh.srt")
    let sibling = stem.appendingPathExtension("en.mp4")
    let siblingCaption = stem.appendingPathExtension("en.zh.srt")
    let manager = FileManager.default
    let temporary = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let first = temporary.appendingPathComponent("字幕.srt")
    let second = temporary.appendingPathComponent("B/字幕.srt")
    let key = SubtitleFiles.key(for: movie)
    let legacyID = UUID().uuidString
    let legacyKey = SubtitleFiles.digest(legacyID)
    let verified = Movie(id: legacyID, url: movie.url, size: movie.size, modified: movie.modified,
                         rootID: movie.rootID, parentID: movie.parentID, migratableSubtitleIDs: [legacyID])
    let verifiedKey = SubtitleFiles.key(for: verified)
    let initial = controller.style
    defer {
        controller.detach()
        controller.style = initial
        for value in [key, legacyKey, verifiedKey] {
            UserDefaults.standard.removeObject(forKey: "subtitle.movie." + value)
            try? manager.removeItem(at: SubtitleFiles.folder(value))
        }
        for url in [chinese, japanese, english, sequel, sibling, siblingCaption, temporary] {
            try? manager.removeItem(at: url)
        }
    }
    try "1\n00:00:01,000 --> 00:00:03,000\n你好".write(to: chinese, atomically: true, encoding: .utf8)
    try "WEBVTT\n\n00:01.000 --> 00:03.000\nこんにちは".write(to: japanese, atomically: true, encoding: .utf8)
    try manager.copyItem(at: movie.url, to: sibling)
    for file in [english, sequel, siblingCaption] { try manager.copyItem(at: chinese, to: file) }
    controller.attach(to: item, movie: movie)
    try await settle()
    let names = Set(controller.tracks.compactMap { $0.url?.lastPathComponent })
    guard names == Set([chinese, japanese, english].map(\.lastPathComponent)),
          let japaneseTrack = controller.tracks.first(where: { $0.url?.lastPathComponent == japanese.lastPathComponent }),
          controller.display(at: 1.1)?.text == "你好", controller.snapshot(at: 1.1) == nil else { throw Failure.match }
    controller.select(controller.primary, second: japaneseTrack.id)
    try await settle()
    controller.style.includeInPNG = true
    controller.delay = 0.5
    guard controller.snapshot(at: 1.1) == nil, controller.snapshot(at: 2)?.text == "你好\nこんにちは" else {
        throw Failure.content
    }
    controller.attach(to: item, movie: movie)
    try await settle()
    guard controller.secondary == japaneseTrack.id, controller.delay == 0.5,
          controller.display(at: 2)?.text == "你好\nこんにちは" else { throw Failure.persisted }
    controller.select("")
    controller.attach(to: item, movie: movie)
    try await settle()
    guard !controller.isEnabled else { throw Failure.disabled }
    try manager.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
    for (url, line) in [(first, "A"), (second, "B")] {
        try "1\n00:00:00,000 --> 00:00:04,000\n\(line)".write(to: url, atomically: true, encoding: .utf8)
    }
    for url in [first, second, second] {
        controller.importFile(url)
        try await settle()
    }
    let imports = controller.tracks.filter { $0.id.hasPrefix("import/") }
    guard imports.count == 2, imports.map(\.title).sorted() == ["字幕", "字幕 2"],
          controller.primary == "import/字幕 2.srt", controller.snapshot(at: 2)?.text == "B" else { throw Failure.collision }
    controller.select(controller.primary, second: "import/字幕.srt")
    try await settle()
    try manager.removeItem(at: temporary)
    let alias = Movie(id: "other/" + movie.id, url: movie.url, size: movie.size, modified: movie.modified,
                      rootID: "other", parentID: "other", storageID: movie.storageID)
    controller.attach(to: item, movie: alias)
    try await settle()
    guard controller.snapshot(at: 2)?.text == "B\nA", controller.delay == 0.5 else { throw Failure.imported }
    guard let selected = controller.tracks.first(where: { $0.id == controller.primary }) else { throw Failure.imported }
    controller.removeImport(japaneseTrack)
    controller.removeImport(selected)
    guard controller.snapshot(at: 2)?.text == "A", controller.secondary == nil,
          manager.fileExists(atPath: japanese.path) else { throw Failure.imported }
    controller.attach(to: item, movie: movie)
    try await settle()
    guard !controller.tracks.contains(where: { $0.id == selected.id }),
          controller.snapshot(at: 2)?.text == "A", controller.secondary == nil else { throw Failure.persisted }

    // A previous release identified imports by path alone. Until the library
    // validates the old history, neither these copies nor the old delay can apply.
    try manager.createDirectory(at: SubtitleFiles.folder(legacyKey), withIntermediateDirectories: true)
    try manager.copyItem(at: chinese, to: SubtitleFiles.folder(legacyKey).appendingPathComponent("旧.srt"))
    let old = SubtitlePreference(primary: "import/旧.srt", secondary: nil, delay: -0.7)
    UserDefaults.standard.set(try JSONEncoder().encode(old), forKey: "subtitle.movie." + legacyKey)
    for (size, date) in [(movie.size + 1, movie.modified), (movie.size, movie.modified.addingTimeInterval(1))] {
        let replacement = Movie(id: legacyID, url: movie.url, size: size, modified: date,
                                rootID: movie.rootID, parentID: movie.parentID, storageID: movie.storageID)
        controller.attach(to: item, movie: replacement)
        try await settle()
        guard controller.delay == 0, !controller.tracks.contains(where: { $0.id.hasPrefix("import/") })
        else { throw Failure.identity }
    }
    controller.attach(to: item, movie: verified)
    try await settle()
    guard controller.primary == old.primary, controller.delay == old.delay,
          controller.display(at: 1.1)?.text == "你好",
          UserDefaults.standard.data(forKey: "subtitle.movie." + legacyKey) == nil,
          !manager.fileExists(atPath: SubtitleFiles.folder(legacyKey).path) else { throw Failure.migration }
}
#endif
