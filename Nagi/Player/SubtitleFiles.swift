import Foundation
import CryptoKit

enum SubtitleFiles {
    static let formats: Set<String> = ["srt", "vtt", "ass", "ssa"]

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func key(for movie: Movie) -> String {
        // The same file can be reached through more than one mount. A replacement
        // at that path must not inherit the previous movie's tracks or delay.
        let stamp = movie.modified.timeIntervalSinceReferenceDate.bitPattern
        return digest("v2\0\(movie.storageID)\0\(movie.size)\0\(stamp)")
    }

    static let root = URL.applicationSupportDirectory.appendingPathComponent("Subtitles", isDirectory: true)

    static func folder(_ key: String) -> URL {
        root.appendingPathComponent(key, isDirectory: true)
    }

    struct Copy: Identifiable, Equatable, Sendable {
        let url: URL
        let date: Date
        let size: Int
        var id: URL { url }
        var key: String { url.deletingLastPathComponent().lastPathComponent }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        let flags = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return flags?.isDirectory == true && flags?.isSymbolicLink == false
    }

    private static func copy(at url: URL) -> Copy? {
        guard formats.contains(url.pathExtension.lowercased()),
              let info = try? url.resourceValues(forKeys: [
                  .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
              ]), info.isRegularFile == true, info.isSymbolicLink == false,
              let date = info.contentModificationDate, let size = info.fileSize else { return nil }
        return Copy(url: url, date: date, size: size)
    }

    // A missing film may have been temporarily moved. Only offer individual
    // copies for review. Never automatically delete anything after a scan.
    static func unmatched(for movies: [Movie], in base: URL = root) async throws -> [Copy] {
        guard isDirectory(base) else { return [] }
        let manager = FileManager.default
        let folders = try manager.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var remaining = Set(folders.map(\.lastPathComponent))
        for movie in movies {
            if remaining.isEmpty { return [] }
            try Task.checkCancellation()
            remaining.remove(key(for: movie))
            remaining.remove(digest(movie.id))
            for legacy in movie.migratableSubtitleIDs { remaining.remove(digest(legacy)) }
        }
        var copies: [Copy] = []
        for directory in folders where remaining.contains(directory.lastPathComponent) {
            try Task.checkCancellation()
            let key = directory.lastPathComponent
            guard key.count == 64, key.allSatisfy(\.isHexDigit), isDirectory(directory) else { continue }
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            copies += files.compactMap { copy(at: $0) }
        }
        return copies.sorted { $0.date > $1.date }
    }

    static func removeImport(_ url: URL, key: String, matching expected: Copy? = nil, in base: URL = root) throws {
        let directory = base.appendingPathComponent(key, isDirectory: true)
        let file = directory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        guard key.count == 64, key.allSatisfy(\.isHexDigit),
              file.standardizedFileURL == url.standardizedFileURL,
              isDirectory(base), isDirectory(directory), let actual = copy(at: file),
              expected == nil || expected == actual else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: file)
    }
}
