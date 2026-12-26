import Combine
import Foundation

// Host-side checks. These use only a disposable directory, never the app's files.
@main
@MainActor
struct HistoryChecks {
    static func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Timed out waiting for a playback history operation")
    }

    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let url = root.appendingPathComponent("Playback.json")
        let stamp = Date(timeIntervalSinceReferenceDate: 100)
        func movie(_ id: String) -> Movie {
            Movie(id: id, url: root.appendingPathComponent(id), size: 1, modified: stamp,
                  rootID: LibraryFolder.localID, parentID: LibraryFolder.localID)
        }
        let a = movie("a.mp4"), b = movie("b.mp4")
        func saved() -> [String: PlaybackEntry]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode([String: PlaybackEntry].self, from: data)
        }

        let initial = VideoLibrary(historyURL: url)
        precondition(!initial.hasHistory && initial.notice == nil && initial.subtitleInventory() == nil)
        try await checkImports(root: root, movie: a)
        initial.record(a, position: 3, duration: 10, finished: false)
        initial.record(b, position: 1, duration: 10, finished: false)
        try await waitFor { saved()?.count == 2 }
        let original = try Data(contentsOf: url)
        guard var malformed = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            fatalError("Expected a playback history dictionary")
        }
        malformed["invalid"] = ["position": "bad"]
        let damaged = try JSONSerialization.data(withJSONObject: malformed)
        try damaged.write(to: url)
        let library = VideoLibrary(historyURL: url)
        precondition(library.resumeTime(for: a) == 3 && library.resumeTime(for: b) == 1 && library.notice != nil)
        library.record(b, position: 2, duration: 10, finished: false)
        try await waitFor { saved()?[b.id]?.position == 2 }
        precondition(saved()?.count == 2 && saved()?[a.id]?.position == 3)
        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(entries.contains { (try? Data(contentsOf: $0)) == damaged })

        // Block both reading and replacing the file with an existing directory.
        let backup = root.appendingPathComponent("saved.json")
        try files.moveItem(at: url, to: backup)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        let blocked = VideoLibrary(historyURL: url)
        precondition(blocked.notice != nil)
        blocked.record(a, position: 4, duration: 10, finished: false)
        library.notice = nil
        var failures = 0
        let observer = library.$notice.compactMap { $0 }.sink { _ in failures += 1 }
        var successes = 0
        library.clearHistory { successes += 1 }
        library.record(a, position: 6, duration: 10, finished: false)
        // The clear and the following save of concurrent progress must both fail.
        try await waitFor { failures >= 2 }
        observer.cancel()
        precondition(successes == 0 && library.resumeTime(for: a) == 6 && library.resumeTime(for: b) == 2)
        try files.removeItem(at: url)
        try files.moveItem(at: backup, to: url)
        blocked.record(a, position: 5, duration: 10, finished: false)
        try await waitFor { saved()?[a.id]?.position == 5 }
        precondition(saved()?[b.id]?.position == 2)
        library.clearHistory { successes += 1 }
        library.clearHistory { successes += 1 }
        library.record(a, position: 7, duration: 10, finished: false)
        try await waitFor { successes == 1 && saved()?[a.id]?.position == 7 }
        precondition(library.resumeTime(for: a) == 7 && library.entry(b) == nil && saved()?.count == 1)

        let truncated = Data("{\"a.mp4\":".utf8)
        try truncated.write(to: url)
        let unreadable = VideoLibrary(historyURL: url)
        precondition(!unreadable.hasHistory && unreadable.notice != nil)
        unreadable.record(a, position: 8, duration: 10, finished: false)
        try await waitFor { saved()?[a.id]?.position == 8 }
        let filesAfterRecovery = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(filesAfterRecovery.contains { (try? Data(contentsOf: $0)) == truncated })
        print("PASS • Playback history recovery, clear failure, retry and concurrent progress")
    }

    private static func checkImports(root: URL, movie: Movie) async throws {
        let manager = FileManager.default
        let base = root.appendingPathComponent("Subtitles", isDirectory: true)
        let replaced = Movie(id: movie.id, url: movie.url, size: movie.size + 1, modified: movie.modified,
                             rootID: movie.rootID, parentID: movie.parentID)
        let old = SubtitleFiles.key(for: movie)
        let current = SubtitleFiles.key(for: replaced)
        let original = root.appendingPathComponent("source.srt")
        try Data("origin".utf8).write(to: original)
        func store(_ key: String) throws -> URL {
            let parent = base.appendingPathComponent(key, isDirectory: true)
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let url = parent.appendingPathComponent("copy.srt")
            try manager.copyItem(at: original, to: url)
            return url
        }
        let stale = try store(old)
        let live = try store(current)
        let legacy = try store(SubtitleFiles.digest(movie.id))
        let unrelated = try store("other")
        let alias = stale.deletingLastPathComponent().appendingPathComponent("linked.srt")
        try manager.createSymbolicLink(at: alias, withDestinationURL: original)
        let linkedFolder = base.appendingPathComponent(SubtitleFiles.digest("link"))
        try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: root)
        let result = try await SubtitleFiles.unmatched(for: [replaced], in: base)
        precondition(result.count == 1, "Expected one stale copy, found \(result.map { $0.url.path })")
        precondition(result[0].url == stale, "Wrong subtitle copy: \(result[0].url) vs \(stale)")
        for invalid in [live, original, alias, linkedFolder.appendingPathComponent("source.srt")] {
            let key = invalid == live ? old : invalid.deletingLastPathComponent().lastPathComponent
            do {
                try SubtitleFiles.removeImport(invalid, key: key, in: base)
                preconditionFailure("Removed a file outside the selected subtitle folder")
            } catch {}
        }
        try Data("changed".utf8).write(to: stale)
        do {
            try SubtitleFiles.removeImport(stale, key: old, matching: result[0], in: base)
            preconditionFailure("Removed a file changed after preview")
        } catch {}
        let latest = try await SubtitleFiles.unmatched(for: [replaced], in: base)
        precondition(latest.count == 1 && latest[0].url == stale)
        try SubtitleFiles.removeImport(stale, key: old, matching: latest[0], in: base)
        precondition(!manager.fileExists(atPath: stale.path))
        for kept in [original, live, legacy, alias, unrelated] {
            precondition(manager.fileExists(atPath: kept.path))
        }
        let afterRemoval = try await SubtitleFiles.unmatched(for: [replaced], in: base)
        precondition(afterRemoval.isEmpty)
        // The player can remove its own selected copy without affecting the
        // same file name in a different movie's folder or the supplied source.
        let other = try store(SubtitleFiles.digest("other-movie"))
        try SubtitleFiles.removeImport(live, key: current, in: base)
        precondition(!manager.fileExists(atPath: live.path))
        for kept in [original, other, legacy] {
            let data = try Data(contentsOf: kept)
            precondition(data == Data("origin".utf8))
        }
        print("PASS • Subtitle copy isolation, movie replacement, link safety and explicit removal")
    }
}
