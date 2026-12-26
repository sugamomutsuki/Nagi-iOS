import Foundation
import CryptoKit
import Combine
import UniformTypeIdentifiers

struct Movie: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let size: Int64
    let modified: Date
    let rootID: String
    let parentID: String
    // The navigation ID belongs to an entry in a folder. The storage ID identifies
    // the underlying path independently of which overlapping mount supplied it.
    let storageID: String
    var migratableSubtitleIDs: [String]
    var name: String { url.deletingPathExtension().lastPathComponent }

    init(id: String, url: URL, size: Int64, modified: Date, rootID: String, parentID: String,
         storageID: String? = nil, migratableSubtitleIDs: [String] = []) {
        self.id = id
        self.url = url
        self.size = size
        self.modified = modified
        self.rootID = rootID
        self.parentID = parentID
        self.storageID = storageID ?? id
        self.migratableSubtitleIDs = migratableSubtitleIDs
    }

    static func isVideoURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["mp4","m4v","mov","3gp","3g2","mpg","mpeg","m2ts","mts","ts","avi","mkv","webm"].contains(ext)
            || UTType(filenameExtension: ext)?.conforms(to: .movie) == true
    }
}

struct PlaybackEntry: Codable, Sendable, Equatable {
    let position: Double
    let duration: Double
    let finished: Bool
    let date: Date
    let fileSize: Int64
    let modified: Date
    // Missing in 1.1.5. An explicit empty array prevents a new film from
    // qualifying for legacy subtitle migration after its first play.
    var legacySubtitleIDs: [String]? = nil
    var sharedPath: String? = nil
    var fraction: Double {
        if finished { return 1 }
        return duration > 0 ? min(1, position / duration) : 0
    }
}

// Decode values independently so a single incompatible record cannot
// invalidate the rest of the dictionary. Preserve the existing JSON format.
private struct HistoryValue: Decodable {
    let entry: PlaybackEntry?

    init(from decoder: Decoder) throws {
        if let item = try? PlaybackEntry(from: decoder), item.duration > 0,
           item.position >= 0, item.position <= item.duration, item.fileSize >= 0 {
            entry = item
        } else {
            entry = nil
        }
    }
}

struct LibraryFolder: Identifiable, Sendable {
    // Stable across container moves. External mounts use UUIDs.
    static let localID = "nagi-documents"
    var isLocalRoot: Bool { id == Self.localID }

    let id: String
    let name: String
    let modified: Date
    var children: [String] = []
    var videos: [Movie] = []
    var count: Int = 0
    var size: Int64 = 0
    var unavailable = false
}

private struct SavedRoot: Codable {
    var id: String
    var title: String
    var bookmark: Data
}

// A mounted folder owns exactly one access grant, including while the player
// or an in-flight scanner is using URLs that descend from it.
private final class FolderAccess: @unchecked Sendable {
    let url: URL
    let scoped: Bool
    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    var usable: Bool {
        scoped || FileManager.default.isReadableFile(atPath: url.path)
    }
    func bookmark() throws -> Data {
        try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

private struct LibraryIndex: Sendable {
    var folders: [String: LibraryFolder] = [:]
    var movies: [String: Movie] = [:]
    var skipped = false
    var aliases: [String: [String]] = [:]

    var uniqueMovies: [Movie] {
        if aliases.isEmpty { return Array(movies.values) }
        return aliases.values.compactMap { ids in ids.min().flatMap { movies[$0] } }
    }

    static func readDocuments() throws -> LibraryIndex {
        var index = LibraryIndex()
        // The app owns Documents. Never store a bookmark or an absolute path for it.
        let local = URL.documentsDirectory
        let localID = LibraryFolder.localID
        let date = (try? local.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        index.folders[localID] = try index.visit(local, root: localID, id: localID, date: date ?? .distantPast)
        return index
    }

    static func read(_ roots: [String: FolderAccess]) throws -> LibraryIndex {
        var index = LibraryIndex()
        for (id, access) in roots {
            try Task.checkCancellation()
            var failure: NSError?
            var scanError: Error?
            NSFileCoordinator().coordinate(readingItemAt: access.url, options: .withoutChanges, error: &failure) { url in
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                do {
                    let folder = try index.visit(url, root: id, id: id, date: modified ?? .distantPast)
                    index.folders[id] = folder
                } catch {
                    scanError = error
                }
            }
            if let scanError { throw scanError }
            // No entry on coordination failure. The saved root stays available for reauthorization.
        }
        return index
    }

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
    ]

    private mutating func visit(_ url: URL, root: String, id: String, date: Date) throws -> LibraryFolder {
        let title = id == LibraryFolder.localID ? "Nagi" : url.lastPathComponent
        var folder = LibraryFolder(id: id, name: title, modified: date)
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(Self.keys), options: [.skipsHiddenFiles])
        } catch {
            folder.unavailable = true
            return folder
        }

        let externalDirectory = root == LibraryFolder.localID ? nil
            : url.resolvingSymlinksInPath().standardizedFileURL
        for file in files {
            try Task.checkCancellation()
            guard let values = try? file.resourceValues(forKeys: Self.keys) else {
                skipped = true
                continue
            }
            guard values.isSymbolicLink != true else { continue }
            // Stable across container-path changes. Never identify content by basename alone.
            let childID = id + "/" + file.lastPathComponent
            let modified = values.contentModificationDate ?? .distantPast
            if values.isDirectory == true {
                let child = try visit(file, root: root, id: childID, date: modified)
                folders[childID] = child
                folder.children.append(childID)
                folder.size += child.size
                folder.count += child.count
            } else if values.isRegularFile == true {
                guard Movie.isVideoURL(file) else { continue }
                let shared = externalDirectory.map { directory -> String in
                    let path = directory.appendingPathComponent(file.lastPathComponent, isDirectory: false)
                        .path.precomposedStringWithCanonicalMapping
                    return "external/" + Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
                }
                let movie = Movie(id: childID, url: file, size: Int64(values.fileSize ?? 0),
                                  modified: modified, rootID: root, parentID: id, storageID: shared)
                if let shared { aliases[shared, default: []].append(childID) }
                folder.videos.append(movie)
                folder.count += 1
                folder.size += movie.size
                movies[childID] = movie
            }
        }
        return folder
    }
}

@MainActor
final class VideoLibrary: ObservableObject {
    @Published private var documents = LibraryIndex()
    @Published private var index = LibraryIndex()
    @Published private var saved: [SavedRoot] = []
    @Published private var history: [String: PlaybackEntry] = [:]
    @Published private(set) var scanning = false
    private(set) var completedScan: UUID?
    @Published var notice: String?

    private let rootKey = "nagi.folderBookmarks.v1"
    private let historyURL: URL
    private var historyLoaded = false
    private var recovery: (bytes: Data, url: URL)?
    private var clearingHistory = false
    private let writer = DispatchQueue(label: "Nagi.playback.persistence", qos: .utility)
    private var grants: [String: FolderAccess] = [:]
    private var work: Task<Void, Never>?
    private var started = false

    init(historyURL: URL = URL.applicationSupportDirectory.appendingPathComponent("Playback.json")) {
        self.historyURL = historyURL
        if let data = UserDefaults.standard.data(forKey: rootKey),
           let value = try? JSONDecoder().decode([SavedRoot].self, from: data) {
            saved = value
        }
        loadHistoryIfNeeded()
    }

    private func loadHistoryIfNeeded() {
        guard !historyLoaded else { return }
        do {
            let bytes = try Data(contentsOf: historyURL)
            let records = try? JSONDecoder().decode([String: HistoryValue].self, from: bytes)
            let valid = records?.compactMapValues(\.entry) ?? [:]
            if records?.count != valid.count {
                let backup = historyURL.deletingLastPathComponent()
                    .appendingPathComponent("Playback-recovery-\(UUID().uuidString).json")
                recovery = (bytes, backup)
                notice = "部分播放记录无法读取。已保留原文件，并载入可用记录。"
            }
            // New progress recorded during a temporary read failure wins.
            history.merge(valid) { current, _ in current }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch. Other read errors must never authorize an empty overwrite.
        } catch {
            notice = "暂时无法读取播放记录，已暂停写入。请稍后下拉刷新。"
            return
        }
        historyLoaded = true
    }

    var roots: [LibraryFolder] {
        let local = documents.folders[LibraryFolder.localID] ?? LibraryFolder(
            id: LibraryFolder.localID, name: "Nagi", modified: .distantPast, unavailable: true)
        return [local] + mounts
    }

    private var mounts: [LibraryFolder] {
        saved.map { root in
            index.folders[root.id] ?? LibraryFolder(id: root.id, name: root.title,
                                                     modified: .distantPast, unavailable: true)
        }
    }

    // Flatten only the presentation. Files keep their parent IDs, queue, and history.
    var homeFolders: [LibraryFolder] {
        let children = documents.folders[LibraryFolder.localID]?.children ?? []
        return children.compactMap { documents.folders[$0] } + mounts
    }
    var homeVideos: [Movie] { documents.folders[LibraryFolder.localID]?.videos ?? [] }
    func isMount(_ id: String) -> Bool { saved.contains { $0.id == id } }

    var recent: [Movie] {
        var seen = Set<String>()
        return history.sorted {
            $0.value.date == $1.value.date ? $0.key < $1.key : $0.value.date > $1.value.date
        }.compactMap { item in
            guard let movie = documents.movies[item.key] ?? index.movies[item.key],
                  entry(movie) != nil, seen.insert(movie.storageID).inserted else { return nil }
            return movie
        }
    }
    var hasHistory: Bool { !history.isEmpty }
    func folder(_ id: String) -> LibraryFolder? { documents.folders[id] ?? index.folders[id] }
    func find(_ text: String) -> [Movie] {
        guard !text.isEmpty else { return [] }
        let matches: (Movie) -> Bool = { $0.url.lastPathComponent.localizedStandardContains(text) }
        return documents.movies.values.filter(matches) + index.uniqueMovies.filter(matches)
    }

    func start() {
        guard !started else { return }
        started = true
        // Give Files a visible item on first launch, even before the first movie.
        // If the user removes the starter folder later, respect that choice.
        let key = "nagi.didPrepareDocuments.v1"
        let files = FileManager.default
        if !UserDefaults.standard.bool(forKey: key) {
            do {
                let local = URL.documentsDirectory
                try files.createDirectory(at: local, withIntermediateDirectories: true)
                if try files.contentsOfDirectory(atPath: local.path).isEmpty {
                    try files.createDirectory(at: local.appendingPathComponent("视频", isDirectory: true),
                                              withIntermediateDirectories: true)
                }
                UserDefaults.standard.set(true, forKey: key)
            } catch {
                notice = "暂时无法准备「我的 iPhone」中的 Nagi 文件夹。请检查剩余空间后重试。"
            }
        }
        refresh()
    }

    func refresh() {
        completedScan = nil
        if !historyLoaded {
            let pending = !history.isEmpty
            loadHistoryIfNeeded()
            if historyLoaded && pending { saveHistory() }
        }
        for i in saved.indices where grants[saved[i].id] == nil {
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: saved[i].bookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                let access = FolderAccess(url)
                guard access.usable else { continue }
                if stale, let bookmark = try? access.bookmark() {
                    saved[i].bookmark = bookmark
                    saved[i].title = url.lastPathComponent
                    saveRoots()
                }
                grants[saved[i].id] = access
            } catch {
                // Keep the offline bookmark visible so it can be reauthorized, not lost.
                continue
            }
        }
        work?.cancel()
        scanning = true
        let scopes = grants
        work = Task {
            // A slow file provider must not prevent the user from playing local movies.
            let local = Task.detached(priority: .userInitiated) { try LibraryIndex.readDocuments() }
            let scan = Task.detached(priority: .userInitiated) { try LibraryIndex.read(scopes) }
            var readLocal = false, readMounts = false
            await withTaskCancellationHandler {
                if let result = try? await local.value, !Task.isCancelled {
                    documents = result
                    readLocal = true
                }
                if let result = try? await scan.value, !Task.isCancelled {
                    index = result
                    readMounts = true
                    reconcileOverlaps()
                }
            } onCancel: {
                local.cancel()
                scan.cancel()
            }
            guard !Task.isCancelled else { return }
            if documents.skipped || index.skipped {
                notice = "部分文件暂时无法读取，请检查文件夹权限后下拉刷新。"
            } else if readLocal && readMounts {
                completedScan = UUID()
            }
            scanning = false
        }
    }

    func waitForRefresh() async {
        refresh()
        await work?.value
    }

    func mount(_ urls: [URL], replacing id: String? = nil) {
        if let id, !isMount(id) { return }
        let local = URL.documentsDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        for url in urls {
            let access = FolderAccess(url)
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            if path == local || path.hasPrefix(local + "/") {
                notice = "这个文件夹已包含在「我的 iPhone」中的 Nagi 里，无需再次添加。"
                continue
            }
            guard access.usable else {
                notice = "未获得文件夹访问权限。你也可以将视频放入「文件」→「我的 iPhone」→「Nagi」。"
                continue
            }
            let duplicate = grants.first { $0.value.url.resolvingSymlinksInPath().standardizedFileURL.path == path }?.key
            if let duplicate, duplicate != id {
                notice = "「\(url.lastPathComponent)」已经添加。"
                continue
            }
            do {
                let root = SavedRoot(id: id ?? UUID().uuidString, title: url.lastPathComponent,
                                     bookmark: try access.bookmark())
                if let id, let i = saved.firstIndex(where: { $0.id == id }) {
                    saved[i] = root
                } else {
                    saved.append(root)
                }
                grants[root.id] = access
            } catch {
                notice = "无法保留「\(url.lastPathComponent)」的访问权限。请重新选择文件夹。"
            }
            if id != nil { break }
        }
        saveRoots()
        refresh()
    }

    func remove(_ id: String) {
        guard saved.contains(where: { $0.id == id }) else { return }
        grants.removeValue(forKey: id)
        saved.removeAll { $0.id == id }
        history = history.filter { !$0.key.hasPrefix(id + "/") }
        saveHistory()
        saveRoots()
        refresh()
    }

    private func saveRoots() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: rootKey) }
    }

    // Keep the older per-mount keys on disk. If a provider is offline, its
    // record survives. When it returns, the most recent valid position wins.
    private func locations(for movie: Movie) -> [String] {
        index.aliases[movie.storageID] ?? [movie.id]
    }

    private func reconcileOverlaps() {
        guard !clearingHistory else { return }
        var changed = false
        var merged = history
        for ids in index.aliases.values where ids.count > 1 {
            let candidates = ids.compactMap { id -> (String, PlaybackEntry)? in
                guard let movie = index.movies[id], let item = entry(movie) else { return nil }
                return (id, item)
            }.sorted { $0.1.date > $1.1.date }
            guard var latest = candidates.first?.1 else { continue }
            latest.sharedPath = index.movies[ids[0]]?.storageID
            var seen = Set<String>()
            latest.legacySubtitleIDs = candidates.flatMap { $0.1.legacySubtitleIDs ?? [$0.0] }
                .filter { seen.insert($0).inserted }
            for id in ids where merged[id] != latest {
                guard let movie = index.movies[id], movie.size == latest.fileSize,
                      movie.modified == latest.modified else { continue }
                merged[id] = latest
                changed = true
            }
        }
        if changed { history = merged; saveHistory() }
    }

    // Only enumerate unmatched imports on request and after a complete scan.
    func subtitleInventory() -> [Movie]? {
        guard completedScan != nil, !scanning,
              !roots.contains(where: \.unavailable),
              !documents.folders.values.contains(where: \.unavailable),
              !index.folders.values.contains(where: \.unavailable) else { return nil }
        return documents.movies.values.map { subtitleSource(for: $0) }
            + index.movies.values.map { subtitleSource(for: $0) }
    }

    func subtitleSource(for movie: Movie) -> Movie {
        var result = movie
        if let previous = entry(movie) {
            result.migratableSubtitleIDs = previous.legacySubtitleIDs ?? [movie.id]
        }
        return result
    }

    func entry(_ movie: Movie) -> PlaybackEntry? {
        guard let item = history[movie.id], item.fileSize == movie.size, item.modified == movie.modified else { return nil }
        return item
    }
    func resumeTime(for movie: Movie) -> Double {
        guard let item = entry(movie), !item.finished else { return 0 }
        return item.position
    }
    func record(_ movie: Movie, position: Double, duration: Double, finished: Bool) {
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        let item = PlaybackEntry(position: finished ? 0 : min(duration, max(0, position)),
                                 duration: duration, finished: finished, date: Date(),
                                 fileSize: movie.size, modified: movie.modified,
                                 legacySubtitleIDs: subtitleSource(for: movie).migratableSubtitleIDs,
                                 sharedPath: movie.rootID == LibraryFolder.localID ? nil : movie.storageID)
        for id in locations(for: movie) { history[id] = item }
        saveHistory()
    }
    func forget(_ movie: Movie) {
        let ids = Set(locations(for: movie))
        history = history.filter { !ids.contains($0.key) && $0.value.sharedPath != movie.storageID }
        saveHistory()
    }
    func clearHistory(onSuccess: @escaping @MainActor @Sendable () -> Void) {
        guard hasHistory, !clearingHistory else { return }
        loadHistoryIfNeeded()
        guard historyLoaded else { return }
        let before = history
        clearingHistory = true
        writeHistory([:]) { success in
            self.clearingHistory = false
            // Keep the list available for retry on failure. New progress may
            // have arrived while the atomic replacement was in flight.
            let changed = self.history != before
            if success {
                self.history = self.history.filter { before[$0.key] != $0.value }
            }
            if changed { self.saveHistory() }
            self.reconcileOverlaps()
            if success { onSuccess() }
        }
    }

    private func saveHistory() {
        guard !clearingHistory else { return }
        loadHistoryIfNeeded()
        guard historyLoaded else { return }
        writeHistory(history)
    }

    private func writeHistory(_ snapshot: [String: PlaybackEntry],
                              completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        let destination = historyURL
        let original = recovery
        writer.async {
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let bytes = try JSONEncoder().encode(snapshot)
                var options: Data.WritingOptions = .atomic
                #if os(iOS)
                options.insert(.completeFileProtectionUntilFirstUserAuthentication)
                #endif
                // If the backup cannot be made, leave Playback.json untouched.
                if let original { try original.bytes.write(to: original.url, options: options) }
                try bytes.write(to: destination, options: options)
                DispatchQueue.main.async {
                    self.recovery = nil
                    completion?(true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.notice = "播放记录保存失败，请检查设备剩余空间。"
                    completion?(false)
                }
            }
        }
    }
}
