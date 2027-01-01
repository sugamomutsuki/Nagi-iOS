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
        precondition(!initial.hasHistory && initial.notice == nil)
        initial.record(a, position: 3, duration: 10, finished: false)
        initial.record(b, position: 1, duration: 10, finished: false)
        try await waitFor { saved()?.count == 2 }
        let original = try Data(contentsOf: url)
        guard var records = try JSONSerialization.jsonObject(with: original) as? [String: [String: Any]] else {
            fatalError("Expected a playback history dictionary")
        }
        // Version 1.1.21 persisted both populated and empty migration arrays.
        records[a.id]?["legacySubtitleIDs"] = [a.id]
        records[b.id]?["legacySubtitleIDs"] = [String]()
        try JSONSerialization.data(withJSONObject: records).write(to: url)
        let upgraded = VideoLibrary(historyURL: url)
        precondition(upgraded.notice == nil && upgraded.resumeTime(for: a) == 3 && upgraded.resumeTime(for: b) == 1)
        print("PASS • Playback history compatibility with 1.1.21")

        records["invalid"] = ["position": "bad"]
        let damaged = try JSONSerialization.data(withJSONObject: records)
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
}
