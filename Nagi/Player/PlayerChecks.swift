#if DEBUG && targetEnvironment(simulator)
import Foundation
import AVFoundation
import SwiftUI

private struct CheckError: LocalizedError {
    let errorDescription: String?
    init(_ problem: String) { errorDescription = problem }
}

@MainActor
private func waitFor(_ label: String, _ test: () -> Bool) async throws {
    for _ in 0..<100 {
        if test() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw CheckError(label)
}

@MainActor
func runChecks(library: VideoLibrary, present: (PlaybackSession) -> Void) async {
    let folder = URL.documentsDirectory
    func signal(_ name: String, _ value: String) {
        try? value.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    do {
        let video = try await SimulatorProbe.run()
        let demo = folder.appendingPathComponent("Films")
        let sub = demo.appendingPathComponent("Summer")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: video, to: sub.appendingPathComponent("Beach 1.mp4"))
        try FileManager.default.copyItem(at: sub.appendingPathComponent("Beach 1.mp4"), to: sub.appendingPathComponent("Beach 2.mp4"))
        library.mount([demo])
        await library.waitForRefresh()
        let films = library.find("Beach").sorted { $0.name < $1.name }
        guard films.count == 2, library.roots.first?.count == 2 else {
            throw CheckError("Folder mounting, recursion or search failed")
        }
        let one = films[0]
        library.record(one, position: 1.25, duration: 8, finished: false)
        let restored = VideoLibrary()
        await restored.waitForRefresh()
        guard restored.find("Beach").count == 2 else { throw CheckError("Bookmark restoration failed") }
        let player = PlaybackSession(one, queue: films, library: library)
        present(player)
        try await waitFor("Autoplay or resume failed") { player.ready && player.player.currentTime().seconds > 1.1 }
        player.pause()
        guard player.landscape else { throw CheckError("Aspect orientation failed") }
        player.rotate()
        guard !player.landscape else { throw CheckError("Portrait failed") }
        player.rotate()
        player.scrub(to: 0.3, ended: false)
        player.scrub(to: 0.8, ended: false)
        try await waitFor("Full-frame preview failed") { abs(player.player.currentTime().seconds - 6.4) < 0.25 }
        player.scrub(to: 0.5, ended: true)
        try await waitFor("Final seek or history failed") {
            abs(player.player.currentTime().seconds - 4) < 0.1 && abs(library.resumeTime(for: one) - 4) < 0.1
        }
        guard !player.playing && !player.scrubbing && player.landscape else { throw CheckError("Scrub changed play state") }
        try await Task.sleep(for: .milliseconds(900))
        signal("ready", "1")
        try await Task.sleep(for: .seconds(4))
        guard abs(VideoLibrary().resumeTime(for: one) - 4) < 0.1 else { throw CheckError("History persistence failed") }
        player.toggle()
        player.hold(true)
        guard player.speed == 2 && player.holding else { throw CheckError("Hold rate failed") }
        player.hold(false)
        guard player.speed == 1 else { throw CheckError("Release hold failed") }
        let prefs = UserDefaults.standard
        prefs.set(EndMode.repeatOne.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.93, ended: true)
        try await waitFor("Loop failed") { player.position < 2 && player.playing && player.movie.id == one.id }
        prefs.set(EndMode.next.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.94, ended: true)
        try await waitFor("Advance failed") { player.movie.id == films[1].id && player.ready }
        prefs.set(EndMode.stop.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.94, ended: true)
        try await waitFor("Pause at end failed") { player.finished && !player.playing }
        guard library.recent.count == 2, library.resumeTime(for: one) == 0 else { throw CheckError("Completion history failed") }
        signal("probe","PASS • media metadata, original PNG, folder bookmark, search, history, playback, orientation, seek preview, speed, loop, next, stop")
    } catch {
        signal("probe","FAIL • " + error.localizedDescription)
    }
}
#endif
