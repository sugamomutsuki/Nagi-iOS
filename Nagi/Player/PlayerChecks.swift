#if DEBUG && targetEnvironment(simulator)
import Foundation
import AVFoundation
import SwiftUI
import UIKit

private struct CheckError: LocalizedError {
    let errorDescription: String?
    init(_ problem: String) { errorDescription = problem }
}

@MainActor
private func waitFor(_ label: String, _ test: () -> Bool) async throws {
    for _ in 0..<250 {
        if test() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw CheckError(label)
}

@MainActor
private func checkPicker(_ folder: URL) throws {
    var results: [URL?] = []
    let view = FolderPicker { results.append($0) }
    let selected = view.makeCoordinator()
    let picker = view.makePicker(delegate: selected)
    guard !picker.allowsMultipleSelection, picker.delegate === selected else {
        throw CheckError("Single selection or picker delegate missing")
    }
    // Simulate UIKit callbacks. Each presentation must complete exactly once.
    selected.documentPicker(picker, didPickDocumentsAt: [folder])
    selected.documentPickerWasCancelled(picker)
    let cancelled = view.makeCoordinator()
    let other = view.makePicker(delegate: cancelled)
    cancelled.documentPickerWasCancelled(other)
    guard results == [folder, nil] else { throw CheckError("Selection or cancellation failed") }
}

@MainActor
private func checkFolders(_ library: VideoLibrary, video: URL) async throws -> [Movie] {
    let files = FileManager.default
    let documents = URL.documentsDirectory
    let sub = documents.appendingPathComponent("Films").appendingPathComponent("Summer", isDirectory: true)
    let first = sub.appendingPathComponent("Beach 1.mp4")
    try files.createDirectory(at: sub, withIntermediateDirectories: true)
    try files.moveItem(at: video, to: first)
    await library.waitForRefresh()
    guard let local = library.roots.first(where: \.isLocalRoot), local.name == "Nagi",
          local.count == 1, library.find("Beach").first?.rootID == local.id else {
        throw CheckError("Automatic discovery in Documents/Films/Summer failed")
    }

    try files.copyItem(at: first, to: sub.appendingPathComponent("Beach 2.mp4"))
    await library.waitForRefresh()
    let films = library.find("Beach").sorted { $0.name < $1.name }
    guard films.count == 2, films.allSatisfy({ $0.rootID == local.id }) else {
        throw CheckError("Local refresh missed a new movie")
    }

    // Exercise a separate bookmark without requesting access to a real user's files.
    let linked = URL.applicationSupportDirectory.appendingPathComponent("Linked", isDirectory: true)
    let original = linked.appendingPathComponent("Forest.mp4")
    try files.createDirectory(at: linked, withIntermediateDirectories: true)
    try files.copyItem(at: first, to: original)
    try checkPicker(linked)
    library.mount([linked])
    await library.waitForRefresh()
    guard let mounted = library.roots.first(where: { !$0.isLocalRoot }),
          mounted.count == 1, library.find("Forest").first?.rootID == mounted.id else {
        throw CheckError("Separate folder mount or search failed")
    }
    let rootVideo = documents.appendingPathComponent("Winter.mp4")
    try files.copyItem(at: first, to: rootVideo)
    await library.waitForRefresh()
    guard library.homeFolders.contains(where: { $0.name == "Films" && !library.isMount($0.id) }),
          library.homeFolders.contains(where: { $0.id == mounted.id && library.isMount($0.id) }),
          !library.homeFolders.contains(where: \.isLocalRoot), library.homeVideos.map(\.name) == ["Winter"] else {
        throw CheckError("Home did not combine local contents and independent mounts")
    }
    let restored = VideoLibrary()
    await restored.waitForRefresh()
    guard restored.roots.first(where: \.isLocalRoot)?.id == local.id,
          restored.find("Beach 1").first?.id == films[0].id,
          restored.find("Forest").first?.rootID == mounted.id else {
        throw CheckError("Local identity or mounted bookmark did not survive reload")
    }
    // Use the detached library so a duplicate-folder notice cannot interrupt playback.
    for url in [documents, sub] {
        restored.mount([url])
        await restored.waitForRefresh()
        guard restored.roots.count == 2, restored.find("Beach").count == 2 else {
            throw CheckError("Duplicate local folder accepted for \(url.lastPathComponent)")
        }
    }
    library.remove(mounted.id)
    await library.waitForRefresh()
    guard library.find("Forest").isEmpty, library.find("Beach").count == 2,
          files.fileExists(atPath: original.path) else {
        throw CheckError("Unmount changed the local library or removed the original file")
    }
    return films
}

@MainActor
func runChecks(library: VideoLibrary, present: (PlaybackSession) -> Void) async {
    let folder = URL.documentsDirectory
    func signal(_ name: String, _ value: String) {
        try? value.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    do {
        let video = try await SimulatorProbe.run()
        let films = try await checkFolders(library, video: video)
        let one = films[0]
        let timeline = SeekOrigin(start: 60, duration: 240, width: 600, onTimeline: true)
        let swipe = SeekOrigin(start: 60, duration: 240, width: 600, onTimeline: false)
        guard timeline.target(0) == 60, timeline.target(30) == 72, timeline.target(-30) == 48,
              timeline.target(-600) == 0, timeline.target(600) == 240,
              swipe.target(120) == 66, swipe.target(-120) == 54 else {
            throw CheckError("Relative seek mapping or boundary clamp failed")
        }
        try await Task.sleep(for: .milliseconds(500))
        signal("library", "ready")
        try await checkSubtitles(SubtitleController(), item: AVPlayerItem(url: one.url), movie: one)
        let time = CMTime(value: 2, timescale: 1)
        let caption = SubtitleSnapshot(text: "你好\nこんにちは", style: SubtitleStyle())
        let plain = try await FrameExporter.pngData(url: one.url, time: time)
        let overlaid = try await FrameExporter.pngData(url: one.url, time: time, caption: caption)
        guard let frame = UIImage(data: overlaid)?.cgImage, frame.width == 640, frame.height == 360,
              plain != overlaid else { throw CheckError("Subtitle PNG resolution or overlay failed") }
        try await Task.sleep(for: .seconds(1))
        library.record(one, position: 1.25, duration: 8, finished: false)
        let player = PlaybackSession(one, queue: films, library: library)
        present(player)
        try await waitFor("Autoplay or resume failed") { player.ready && player.player.currentTime().seconds > 1.1 }
        player.pause()
        guard player.landscape else { throw CheckError("Aspect orientation failed") }
        func windowIsWide() -> Bool {
            guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return false }
            return window.bounds.width > window.bounds.height
        }
        try await Task.sleep(for: .milliseconds(1100))
        let beganWide = windowIsWide()
        player.rotate()
        try await Task.sleep(for: .milliseconds(950))
        let wentTall = !windowIsWide()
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
        let nativeRotation = beganWide && wentTall && windowIsWide()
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
        signal("probe","PASS • native scene rotation=\(nativeRotation), relative seek, subtitle parsing, matching, bilingual display, offset, memory, manual import, original and subtitled PNG, home contents, media metadata, UIKit picker configuration and callbacks, Documents discovery and refresh, local identity, duplicate prevention, bookmark restore, unmount, search, history, playback, orientation, seek preview, speed, loop, next, stop")
    } catch {
        signal("probe","FAIL • " + error.localizedDescription + " " + String(describing: error))
    }
}
#endif
