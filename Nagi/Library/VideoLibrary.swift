import Foundation
import Combine
import UniformTypeIdentifiers

struct Movie: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let size: Int64
    let modified: Date
    let rootID: String
    let parentID: String
    var name: String { url.deletingPathExtension().lastPathComponent }
}

struct PlaybackEntry: Codable, Sendable {
    let position: Double
    let duration: Double
    let finished: Bool
    let date: Date
    let fileSize: Int64
    let modified: Date
    var fraction: Double {
        if finished { return 1 }
        return duration > 0 ? min(1, position / duration) : 0
    }
}

struct LibraryFolder: Identifiable, Sendable {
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
    func bookmark() throws -> Data {
        try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

private struct LibraryIndex: Sendable {
    var folders: [String: LibraryFolder] = [:]
    var movies: [String: Movie] = [:]
    var skipped = false

    static func read(_ roots: [String: FolderAccess]) async throws -> LibraryIndex {
        var index = LibraryIndex()
        for (id, access) in roots {
            try Task.checkCancellation()
            let modified = (try? access.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            index.folders[id] = try index.visit(access.url, root: id, id: id, date: modified ?? .distantPast)
        }
        return index
    }

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
    ]

    private mutating func visit(_ url: URL, root: String, id: String, date: Date) throws -> LibraryFolder {
        var folder = LibraryFolder(id: id, name: url.lastPathComponent, modified: date)
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(Self.keys), options: [.skipsHiddenFiles])
        } catch {
            folder.unavailable = true
            return folder
        }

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
                let ext = file.pathExtension.lowercased()
                guard ["mp4","m4v","mov","3gp","3g2","mpg","mpeg","m2ts","mts","ts","avi","mkv","webm"].contains(ext)
                    || UTType(filenameExtension: ext)?.conforms(to: .movie) == true else { continue }
                let movie = Movie(id: childID, url: file, size: Int64(values.fileSize ?? 0),
                                  modified: modified, rootID: root, parentID: id)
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
    @Published private var index = LibraryIndex()
    @Published private var saved: [SavedRoot] = []
    @Published private var history: [String: PlaybackEntry] = [:]
    @Published private(set) var scanning = false
    @Published var notice: String?

    private let rootKey = "nagi.folderBookmarks.v1"
    private let historyURL = URL.applicationSupportDirectory.appendingPathComponent("Playback.json")
    private let writer = DispatchQueue(label: "Nagi.playback.persistence", qos: .utility)
    private var grants: [String: FolderAccess] = [:]
    private var work: Task<Void, Never>?
    private var started = false

    init() {
        if let data = UserDefaults.standard.data(forKey: rootKey),
           let value = try? JSONDecoder().decode([SavedRoot].self, from: data) {
            saved = value
        }
        if let data = try? Data(contentsOf: historyURL),
           let value = try? JSONDecoder().decode([String: PlaybackEntry].self, from: data) {
            history = value
        }
    }

    var roots: [LibraryFolder] {
        saved.map { root in
            index.folders[root.id] ?? LibraryFolder(id: root.id, name: root.title,
                                                     modified: .distantPast, unavailable: true)
        }
    }
    var recent: [Movie] {
        history.sorted { $0.value.date > $1.value.date }.compactMap { item in
            guard let movie = index.movies[item.key], entry(movie) != nil else { return nil }
            return movie
        }
    }
    var hasHistory: Bool { !history.isEmpty }
    func folder(_ id: String) -> LibraryFolder? { index.folders[id] }
    func find(_ text: String) -> [Movie] {
        guard !text.isEmpty else { return [] }
        return index.movies.values.filter { $0.url.lastPathComponent.localizedStandardContains(text) }
    }

    func start() {
        guard !started else { return }
        started = true
        refresh()
    }

    func refresh() {
        for i in saved.indices where grants[saved[i].id] == nil {
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: saved[i].bookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                let access = FolderAccess(url)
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
        scanning = !saved.isEmpty
        let scopes = grants
        work = Task {
            let scan = Task.detached(priority: .userInitiated) { try await LibraryIndex.read(scopes) }
            let result = await withTaskCancellationHandler {
                try? await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard !Task.isCancelled else { return }
            if let result {
                index = result
                if result.skipped {
                    notice = "部分文件暂时无法读取，请检查文件夹权限后下拉刷新。"
                }
            }
            scanning = false
        }
    }

    func waitForRefresh() async {
        refresh()
        await work?.value
    }

    func mount(_ urls: [URL], replacing id: String? = nil) {
        for url in urls {
            let access = FolderAccess(url)
            let duplicate = grants.first { $0.value.url.standardizedFileURL.path == url.standardizedFileURL.path }?.key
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
                                 fileSize: movie.size, modified: movie.modified)
        history[movie.id] = item
        saveHistory()
    }
    func forget(_ movie: Movie) {
        history.removeValue(forKey: movie.id)
        saveHistory()
    }
    func clearHistory() {
        history.removeAll()
        saveHistory()
    }
    private func saveHistory() {
        let snapshot = history
        let destination = historyURL
        writer.async {
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let bytes = try JSONEncoder().encode(snapshot)
                try bytes.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                DispatchQueue.main.async { self.notice = "播放记录保存失败，请检查设备剩余空间。" }
            }
        }
    }
}
