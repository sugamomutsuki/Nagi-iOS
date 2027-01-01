#if DEBUG && targetEnvironment(simulator)
import Foundation
import Combine
import AVFoundation
import SwiftUI
import UIKit

// Only the disposable simulator uses these events to capture the real views.
enum ProbeScreen {
    case details(Movie?), recent, settings, search, cancelSearch, library, playlist, speed, options, close
    case searchText(String), focusSearch(Bool), openHomeMovie(String), exitPlayer
    case tapMovie, readControls((Bool) -> Void)
    @MainActor static let requests = PassthroughSubject<ProbeScreen, Never>()
}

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
    let nested = linked.appendingPathComponent("Season", isDirectory: true)
    let original = nested.appendingPathComponent("Forest.mp4")
    try files.createDirectory(at: nested, withIntermediateDirectories: true)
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
    guard let parentMovie = library.find("Forest").first else { throw CheckError("Missing nested movie") }
    library.record(parentMovie, position: 2, duration: 8, finished: false)
    library.mount([nested])
    await library.waitForRefresh()
    guard let child = library.roots.first(where: { $0.name == "Season" }),
          let childMovie = child.videos.first, parentMovie.id != childMovie.id,
          parentMovie.storageID == childMovie.storageID, library.find("Forest").count == 1,
          library.resumeTime(for: childMovie) == 2, library.recent.count == 1 else {
        throw CheckError("Overlapping mounts duplicated results or lost history")
    }
    library.record(childMovie, position: 4, duration: 8, finished: false)
    guard library.resumeTime(for: parentMovie) == 4 else { throw CheckError("Parent progress not shared") }
    library.remove(mounted.id)
    await library.waitForRefresh()
    guard library.find("Forest").count == 1, library.resumeTime(for: childMovie) == 4,
          library.recent.count == 1 else { throw CheckError("Unmount lost shared playback record") }
    library.remove(child.id)
    await library.waitForRefresh()
    guard library.find("Forest").isEmpty, library.recent.isEmpty, library.find("Beach").count == 2,
          files.fileExists(atPath: original.path) else {
        throw CheckError("Unmount changed the local library or removed the original file")
    }
    return films
}

@MainActor
private func checkLoadWithoutResume(_ movie: Movie, library: VideoLibrary) async throws {
    let prefs = UserDefaults.standard
    let old = prefs.bool(forKey: NagiKeys.resume)
    prefs.set(false, forKey: NagiKeys.resume)
    let probe = PlaybackSession(movie, queue: [movie], library: library)
    defer {
        probe.stop()
        prefs.set(old, forKey: NagiKeys.resume)
    }
    probe.start()
    probe.pause()
    try await waitFor("Opening with resume disabled failed") { probe.ready }
    guard !probe.selectMovie(id: movie.id), probe.position == 0,
          !probe.playing, library.resumeTime(for: movie) == 1.25 else {
        throw CheckError("Loading without playback destroyed previous progress")
    }
}

@MainActor
private func checkPlaylistSelection(_ player: PlaybackSession, next: Movie) async throws {
    let first = player.movie
    let original = player.player.currentItem
    let bookmark = player.library.resumeTime(for: first)
    guard let outside = player.library.homeVideos.first,
          !player.selectMovie(id: first.id), !player.selectMovie(id: outside.id),
          player.player.currentItem === original, !player.playing else {
        throw CheckError("Current or out-of-folder selection changed playback")
    }
    player.library.record(next, position: 1.75, duration: 8, finished: false)
    guard player.selectMovie(id: next.id) else { throw CheckError("Could not switch playlist items") }
    try await waitFor("Playlist selection did not start playing") {
        player.ready && player.movie.id == next.id && player.player.rate > 0
    }
    // Check at startup, before ordinary playback could reach the saved time.
    guard player.player.currentTime().seconds >= 1.7, player.library.resumeTime(for: first) == bookmark,
          player.selectMovie(id: first.id) else { throw CheckError("Playlist lost an item or its progress") }
    try await waitFor("Returning through the playlist did not start playing") {
        player.ready && player.movie.id == first.id && player.player.rate > 0
    }
    player.pause()
    guard player.player.currentTime().seconds >= bookmark - 0.05 else {
        throw CheckError("Returning through the playlist lost the resume point")
    }
}

@MainActor
private func checkBackgroundPlayback(_ player: PlaybackSession) async throws {
    guard player.player.audiovisualBackgroundPlaybackPolicy == .continuesIfPossible else {
        throw CheckError("AVPlayer background playback policy is missing")
    }
    player.updateScenePhase(.inactive)
    player.updateScenePhase(.active)
    player.updateScenePhase(.background)
    player.updateScenePhase(.active)
    guard !player.playing, player.player.rate == 0 else { throw CheckError("Resumed a manually paused movie") }

    player.toggle()
    try await waitFor("Movie did not start before opening overlay") { player.player.rate > 0 }
    let start = player.player.currentTime().seconds
    player.updateScenePhase(.inactive)
    player.updateScenePhase(.inactive)
    guard player.playing, player.player.rate == Float(player.rate) else { throw CheckError("Overlay paused AVPlayer") }
    try await waitFor("Overlay stopped the media clock") { player.player.currentTime().seconds > start }
    player.updateScenePhase(.active)
    guard player.playing, player.player.rate == Float(player.rate) else { throw CheckError("Closing overlay changed rate") }

    // A cancelled touch must not carry a temporary speed or an unfinished seek into the background.
    guard player.hold(true) else { throw CheckError("Could not start temporary speed") }
    player.updateScenePhase(.inactive)
    guard !player.holding, player.player.rate == Float(player.rate) else { throw CheckError("Held speed stuck") }
    player.updateScenePhase(.active)
    player.scrub(to: 0.25, ended: false)
    let target = player.position
    player.updateScenePhase(.inactive)
    player.updateScenePhase(.background)
    try await waitFor("Seek did not finish during background playback") {
        !player.scrubbing && player.playing && player.player.rate > 0 && player.player.currentTime().seconds > target
    }
    player.updateScenePhase(.inactive)
    player.updateScenePhase(.active)
    guard player.playing, abs(player.position - player.player.currentTime().seconds) < 0.2 else {
        throw CheckError("Foreground position was out of sync")
    }
    player.updateScenePhase(.inactive)
    player.pause()
    player.updateScenePhase(.active)
    guard !player.playing, player.player.rate == 0 else { throw CheckError("Explicit pause during overlay was ignored") }

    let audio = AVAudioSession.sharedInstance()
    player.toggle()
    player.updateScenePhase(.background)
    guard player.playing, player.player.rate > 0 else { throw CheckError("Background paused AVPlayer") }
    NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: audio,
        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
    player.updateScenePhase(.active)
    guard !player.playing, player.player.rate == 0 else { throw CheckError("Resumed after disconnection") }
    player.toggle()
    player.updateScenePhase(.inactive)
    NotificationCenter.default.post(name: AVAudioSession.didBecomeInactiveNotification, object: audio)
    player.updateScenePhase(.active)
    guard !player.playing, player.player.rate == 0 else { throw CheckError("Resumed after interruption") }
}

@MainActor
private func checkFeedback() throws {
    let hour = MovieClock(duration: 3599.8, position: 3599.7)
    let tail = MovieClock(duration: 148.2, position: 148.1)
    guard hour.total == "1:00:00", hour.elapsed == "0:59:59", hour.remaining == "0:00:01",
          tail.total == "02:28", tail.remaining == "00:01",
          MovieClock(duration: 148.2, position: 148.2).remaining == "00:00",
          MovieClock(duration: .infinity).seconds == 0 else { throw CheckError("Time formatting failed") }
    for play in [true, false] {
        let icon = PlayerControlIcon.playPause(showPlay: play)
        guard icon.diameter == 92, icon.fontSize == 41, icon.symbol == (play ? "play.fill" : "pause.fill")
        else { throw CheckError("Mismatched playback symbol") }
    }
    let first = PlaybackFeedback(direction: 1, distance: 10, now: 1)
    let second = PlaybackFeedback(direction: 1, distance: 10, after: first, now: 1.16)
    let third = PlaybackFeedback(direction: 1, distance: 10, after: second, now: 1.34)
    let later = PlaybackFeedback(direction: 1, distance: 10, after: third, now: 1.9)
    let reversed = PlaybackFeedback(direction: -1, distance: 6, after: third, now: 1.55)
    let reset = PlaybackFeedback(direction: 1, distance: 10, after: third, now: 2.3)
    let center = PlaybackFeedback(direction: 0, after: first, now: 1.25)
    guard first.seconds == 10, first.pulses.count == 1, second.pulses.count == 2,
          third.pulses.count == 3, third.seconds == 30, third.pulses.first?.id == first.latest.id,
          later.pulses.count == 2, later.seconds == 40, reversed.pulses.count == 1,
          reversed.seconds == 6, reset.pulses.count == 1, reset.seconds == 10,
          center.pulses.isEmpty, center.lifetime == 0.6 else {
        throw CheckError("Seek pulse identity, expiry, direction, accumulation or reset failed")
    }
}

@MainActor
private func checkTactileFeedback() throws {
    let prefs = UserDefaults.standard
    let wasEnabled = prefs.bool(forKey: NagiKeys.haptics)
    defer { prefs.set(wasEnabled, forKey: NagiKeys.haptics) }
    let haptics = PlaybackHaptics()
    var events: [PlaybackHaptics.Signal] = []
    haptics.observeSignal = { events.append($0) }
    var mode = EndMode.stop
    let binding = haptics.choice(Binding(get: { mode }, set: { mode = $0 }))
    var delay = ControlHideDelay.defaultValue
    let delayBinding = haptics.choice(Binding(get: { delay }, set: { delay = $0 }))
    prefs.set(true, forKey: NagiKeys.haptics)
    binding.wrappedValue = .stop
    binding.wrappedValue = .next
    binding.wrappedValue = .next
    delayBinding.wrappedValue = .never
    delayBinding.wrappedValue = .never
    haptics.temporaryRate(entering: true)
    haptics.temporaryRate(entering: false)
    haptics.success()
    guard mode == .next, delay == .never, events == [.selection, .selection, .temporaryRate(entering: true),
        .temporaryRate(entering: false), .success] else {
        throw CheckError("Selection or hold feedback failed")
    }
    events.removeAll()
    prefs.set(false, forKey: NagiKeys.haptics)
    binding.wrappedValue = .repeatOne
    delayBinding.wrappedValue = .three
    haptics.temporaryRate(entering: true)
    haptics.temporaryRate(entering: false)
    haptics.success()
    haptics.shutter()
    haptics.failure()
    guard events.isEmpty, mode == .repeatOne, delay == .three else { throw CheckError("Disabled feedback or choice failed") }
}

@MainActor
private func checkControlHiding(_ player: PlaybackSession) async throws -> Duration {
    let prefs = UserDefaults.standard
    let key = NagiKeys.controlHideDelay
    guard prefs.integer(forKey: key) == 5, ControlHideDelay.defaultValue == .five,
          ControlHideDelay.allCases.map(\.rawValue) == [2, 3, 5, 10, 0],
          ControlHideDelay.never.rawValue == 0, ControlHideDelay.never.duration == nil,
          ControlHideDelay.allCases.filter({ $0 != .never }).allSatisfy({ $0.duration == .seconds($0.rawValue) }) else {
        throw CheckError("Wrong controls timeout options or default")
    }
    @MainActor func expectControls(_ expected: Bool, _ message: String) async throws {
        var result: Bool?
        try await waitFor(message) {
            ProbeScreen.requests.send(.readControls { result = $0 })
            return result == expected
        }
    }

    // Rewind between timing checks on the eight-second fixture. Allow for
    // scheduling delays while distinguishing the two, three and five second timers.
    let oldRate = player.rate
    defer {
        player.pause()
        player.setRate(oldRate)
        prefs.removeObject(forKey: key)
    }
    player.skip(-10)
    player.setRate(0.5)
    try await waitFor("Could not rewind for timeout check") { player.player.currentTime().seconds < 1 }
    try await expectControls(true, "Missing paused controls")
    let defaultStart = ContinuousClock.now
    player.toggle()
    try await expectControls(false, "Default timeout did not hide the controls")
    let initialDelay = ContinuousClock.now - defaultStart
    guard player.playing, initialDelay >= .milliseconds(4900), initialDelay < .seconds(8) else {
        throw CheckError("Unexpected default controls timeout: \(initialDelay)")
    }
    prefs.set(ControlHideDelay.two.rawValue, forKey: key)
    let shortStart = ContinuousClock.now
    ProbeScreen.requests.send(.tapMovie)
    try await expectControls(true, "Tap did not reveal controls for two-second timeout")
    try await expectControls(false, "Two-second timeout did not hide the controls")
    let shortDelay = ContinuousClock.now - shortStart
    guard player.playing, shortDelay >= .milliseconds(1900), shortDelay < .milliseconds(2900) else {
        throw CheckError("Unexpected two-second controls timeout: \(shortDelay)")
    }
    player.pause()
    player.skip(-10)
    prefs.set(ControlHideDelay.three.rawValue, forKey: key)
    try await waitFor("Could not rewind after short timeout") { player.player.currentTime().seconds < 1 }
    try await expectControls(true, "Pause did not reveal controls")
    player.toggle()
    try await Task.sleep(for: .milliseconds(300))
    player.pause()
    try await Task.sleep(for: .milliseconds(3200))
    try await expectControls(true, "Paused controls timed out")
    player.toggle()
    ProbeScreen.requests.send(.speed)
    try await Task.sleep(for: .milliseconds(3200))
    try await expectControls(true, "Controls timed out behind the speed menu")
    let start = ContinuousClock.now
    ProbeScreen.requests.send(.close)
    try await expectControls(false, "Controls did not hide after menu dismissal")
    let menuDelay = ContinuousClock.now - start
    guard menuDelay >= .milliseconds(2900), menuDelay < .milliseconds(4900) else {
        throw CheckError("Unexpected controls timeout after menu dismissal: \(menuDelay)")
    }
    ProbeScreen.requests.send(.tapMovie)
    try await expectControls(true, "Tap did not show controls")
    try await Task.sleep(for: .milliseconds(250))
    prefs.set(ControlHideDelay.never.rawValue, forKey: key)
    try await Task.sleep(for: .milliseconds(3450))
    guard player.playing else { throw CheckError("Playback stopped during timeout check") }
    try await expectControls(true, "Never did not cancel the active timeout")
    ProbeScreen.requests.send(.tapMovie)
    try await expectControls(false, "Manual hide failed with Never")
    ProbeScreen.requests.send(.tapMovie)
    try await expectControls(true, "Manual reveal failed with Never")
    return shortDelay
}

@MainActor
private func checkClearFeedback(_ library: VideoLibrary, movie: Movie) async throws {
    let prefs = UserDefaults.standard
    let original = prefs.bool(forKey: NagiKeys.haptics)
    defer { prefs.set(original, forKey: NagiKeys.haptics) }
    let haptics = PlaybackHaptics()
    var events: [PlaybackHaptics.Signal] = []
    haptics.observeSignal = { events.append($0) }
    var callbacks = 0
    let completion: @MainActor @Sendable () -> Void = {
        callbacks += 1
        haptics.success()
    }
    for enabled in [true, false] {
        prefs.set(enabled, forKey: NagiKeys.haptics)
        events.removeAll()
        library.record(movie, position: 2, duration: 8, finished: false)
        let expected = callbacks + 1
        library.clearHistory(onSuccess: completion)
        library.clearHistory(onSuccess: completion) // No second success for empty history.
        try await waitFor("Missing history write completion") { callbacks >= expected }
        guard callbacks == expected, events == (enabled ? [.success] : []),
              !library.hasHistory, !VideoLibrary().hasHistory, library.resumeTime(for: movie) == 0,
              FileManager.default.fileExists(atPath: movie.url.path) else {
            throw CheckError("Clear history persistence, original file or haptics gate failed")
        }
    }
}

@MainActor
private func movieLayer(in view: UIView) -> AVPlayerLayer? {
    if view is MovieCanvas {
        return view.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first
    }
    for child in view.subviews {
        if let layer = movieLayer(in: child) { return layer }
    }
    return nil
}

@MainActor
private func checkPlayerExit(_ player: AVPlayer, in window: UIWindow) async throws {
    guard player.currentItem != nil else { throw CheckError("No item to close") }
    ProbeScreen.requests.send(.exitPlayer)
    // The library must already be portrait when the close action releases the movie.
    try await waitFor("Player did not close") { player.currentItem == nil }
    guard window.bounds.height > window.bounds.width else {
        throw CheckError("Player closed over a landscape library")
    }
    try await waitFor("Movie canvas survived dismissal") { movieLayer(in: window) == nil }
}

@MainActor
private func checkSnapshotFeedback(_ player: PlaybackSession) async throws {
    // Exercise both outcomes and a rapid second tap without writing to Photos.
    let haptics = PlaybackHaptics()
    var events: [PlaybackHaptics.Signal] = []
    haptics.observeSignal = { events.append($0) }
    player.snapshot(haptics: haptics) { _, _ in }
    player.snapshot(haptics: haptics) { _, _ in throw CheckError("Duplicate shutter") }
    try await waitFor("Mock screenshot failed") { !player.saving }
    guard events == [.shutter] else { throw CheckError("Expected a single shutter") }
    player.snapshot(haptics: haptics) { _, _ in throw CheckError("Simulated save error") }
    try await waitFor("Mock failure failed") { !player.saving }
    guard events == [.shutter, .shutter, .failure] else { throw CheckError("Save failure feedback missing") }
    player.message = nil
}

@MainActor
private func checkNavigation(_ name: String, searchFocused: Bool? = nil) throws {
    guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else {
        throw CheckError("Missing window for " + name)
    }
    // A collapsed search field can be absent from a screenshot but still installed
    // on the navigation item and revealed by a pull-down.
    var foundSearch = false
    func inspect(_ view: UIView) throws {
        guard !view.isHidden, view.alpha > 0.01 else { return }
        if let field = view as? UISearchTextField,
           field.convert(field.bounds, to: window).intersects(window.bounds) {
            guard let searchFocused, field.isFirstResponder == searchFocused else {
                throw CheckError("Unexpected search focus on " + name)
            }
            // On this portrait iPhone, the idle drawer sits below both
            // the toolbar and the expanded large title.
            let y = field.convert(field.bounds, to: window).midY - window.safeAreaInsets.top
            let expected: Range<CGFloat> = searchFocused ? 0..<50 : 100..<150
            guard expected.contains(y) else {
                throw CheckError("Unexpected search field position on \(name), y=\(y)")
            }
            foundSearch = true
        }
        if let bar = view as? UINavigationBar, bar.convert(bar.bounds, to: window).intersects(window.bounds) {
            if searchFocused == nil, bar.topItem?.searchController != nil {
                throw CheckError("Unexpected navigation search controller on " + name)
            }
        }
        for subview in view.subviews { try inspect(subview) }
    }
    try inspect(window)
    if searchFocused != nil && !foundSearch { throw CheckError("Missing search field on " + name) }
}

@MainActor
func runChecks(library: VideoLibrary, present: (PlaybackSession) -> Void) async {
    let folder = URL.documentsDirectory
    func signal(_ name: String, _ value: String) {
        try? value.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    @MainActor func capture(_ screen: ProbeScreen? = nil, name: String) async throws {
        if let screen { ProbeScreen.requests.send(screen) }
        try await Task.sleep(for: .milliseconds(900))
        // simctl can take several seconds on a cold host. Keep this scene
        // visible until the capture has actually completed.
        let marker = folder.appendingPathComponent("capture-" + name + ".txt")
        try Data("ready".utf8).write(to: marker, options: .atomic)
        while FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(125))
        }
    }
    do {
        try checkFeedback()
        try checkTactileFeedback()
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
        for rect in [CGRect(x: 0, y: 0, width: 345, height: 44),
                     CGRect(x: -8.8, y: -5.31, width: 817.6, height: 48.62)] {
            let xs: [CGFloat] = [rect.minX - 20, 0, rect.midX, rect.maxX - 10, rect.maxX + 20]
            let ys: [CGFloat] = [rect.minY - 10, 5, rect.midY, rect.maxY + 10]
            for x in xs {
                for y in ys {
                    let center = TimelineBar.highlightCenter(at: CGPoint(x: x, y: y), in: rect)
                    guard abs(rect.minX + center.x * rect.width - min(rect.maxX, max(rect.minX, x))) < 0.001,
                          abs(rect.minY + center.y * rect.height - min(rect.maxY, max(rect.minY, y))) < 0.001
                    else { throw CheckError("Timeline highlight drifted from the touch") }
                }
            }
        }
        try await capture(name: "library")
        try checkNavigation("library")
        let time = CMTime(value: 2, timescale: 1)
        let png = try await FrameExporter.pngData(url: one.url, time: time)
        guard let frame = UIImage(data: png)?.cgImage, frame.width == 640, frame.height == 360 else {
            throw CheckError("PNG resolution failed")
        }
        try await Task.sleep(for: .seconds(1))
        try await capture(.details(one), name: "information")
        ProbeScreen.requests.send(.details(nil))
        // Capture the first separator with two rows and again after removing the newest.
        for film in films { library.record(film, position: 2, duration: 8, finished: false) }
        guard library.recent.count == 2, let newest = library.recent.first else {
            throw CheckError("Expected two rows in Recents")
        }
        try await capture(.recent, name: "recent")
        try checkNavigation("recent")
        library.forget(newest)
        try await capture(.settings, name: "settings")
        try checkNavigation("settings")
        try await capture(.search, name: "search")
        try checkNavigation("first selection", searchFocused: false)
        ProbeScreen.requests.send(.search)
        try await Task.sleep(for: .milliseconds(900))
        try checkNavigation("second selection", searchFocused: true)
        try await capture(.searchText("Beach"), name: "search-results")
        try await capture(.cancelSearch, name: "after-results")
        try checkNavigation("cancel with results", searchFocused: false)
        ProbeScreen.requests.send(.search)
        try await Task.sleep(for: .milliseconds(650))
        try checkNavigation("reopen after cancellation", searchFocused: true)
        ProbeScreen.requests.send(.searchText("Beach"))
        try await Task.sleep(for: .milliseconds(300))
        try await capture(.focusSearch(false), name: "search-unfocused")
        try await capture(.searchText(""), name: "search-idle")
        ProbeScreen.requests.send(.focusSearch(true))
        try await Task.sleep(for: .milliseconds(650))
        try await capture(.cancelSearch, name: "after-search")
        try checkNavigation("after-search", searchFocused: false)
        try await capture(.recent, name: "recent-return")
        try checkNavigation("recent-return")
        guard library.recent.count == 1, let remaining = library.recent.first, remaining.id != newest.id else {
            throw CheckError("Removing the newest movie did not promote the remaining row")
        }
        library.forget(remaining)
        try await capture(.library, name: "library-return")
        try checkNavigation("library-return")
        library.record(one, position: 1.25, duration: 8, finished: false)
        try await checkLoadWithoutResume(one, library: library)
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
        try await capture(name: "player")
        try await capture(.playlist, name: "playlist")
        try await capture(.speed, name: "speed")
        try await capture(.options, name: "options")
        ProbeScreen.requests.send(.close)
        try await checkSnapshotFeedback(player)
        guard abs(VideoLibrary().resumeTime(for: one) - 4) < 0.1 else { throw CheckError("History persistence failed") }
        try await checkPlaylistSelection(player, next: films[1])
        try await checkBackgroundPlayback(player)
        let shortDelay = try await checkControlHiding(player)
        guard !player.hold(true), !player.holding else { throw CheckError("Hold while paused") }
        player.toggle()
        guard player.hold(true), !player.hold(true), player.speed == 2, player.holding else {
            throw CheckError("Hold rate or repeated entry failed")
        }
        guard player.hold(false), !player.hold(false), player.speed == 1 else {
            throw CheckError("Release hold or repeated release failed")
        }
        player.setRate(2)
        guard !player.hold(true), !player.holding else { throw CheckError("Redundant hold") }
        player.setRate(1)
        let prefs = UserDefaults.standard
        prefs.set(EndMode.repeatOne.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.93, ended: true)
        try await waitFor("Loop failed") { player.position < 2 && player.playing && player.movie.id == one.id }
        library.record(films[1], position: 2.0, duration: 8, finished: false)
        prefs.set(EndMode.next.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.94, ended: true)
        try await waitFor("Advance failed") { player.movie.id == films[1].id && player.ready }
        guard player.position >= 2, library.resumeTime(for: films[1]) >= 2 else {
            throw CheckError("Advancing to a movie overwrote its progress")
        }
        try await waitFor("Next item did not resume") { player.player.currentTime().seconds >= 2 }
        prefs.set(EndMode.stop.rawValue, forKey: NagiKeys.mode)
        player.scrub(to: 0.94, ended: true)
        try await waitFor("Pause at end failed") { player.finished && !player.playing }
        guard library.recent.count == 2, library.resumeTime(for: one) == 0 else { throw CheckError("Completion history failed") }
        player.skip(10)
        player.scrub(to: 1, ended: true)
        guard player.finished, library.entry(films[1])?.finished == true else {
            throw CheckError("A redundant seek cleared the completed state")
        }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let home = library.homeVideos.first else { throw CheckError("Missing home movie or player window") }
        // The advanced movie has no visible source. Then open an actual grid cell
        // and close during playback to exercise the thumbnail return path as well.
        try await checkPlayerExit(player.player, in: window)
        try await capture(name: "queue-return")
        ProbeScreen.requests.send(.openHomeMovie(home.name))
        try await waitFor("Home video did not start in landscape") {
            guard let layer = movieLayer(in: window), let canvas = layer.superlayer,
                  canvas.bounds.width > canvas.bounds.height, layer.isReadyForDisplay,
                  let playing = layer.player, let asset = playing.currentItem?.asset as? AVURLAsset else { return false }
            return asset.url.lastPathComponent == home.url.lastPathComponent && playing.currentTime().seconds > 0
        }
        try await capture(name: "home-player")
        try await capture(.playlist, name: "single-playlist")
        ProbeScreen.requests.send(.close)
        guard let playing = movieLayer(in: window)?.player else { throw CheckError("Lost home player") }
        try await checkPlayerExit(playing, in: window)
        try await capture(name: "home-return")
        try checkNavigation("home-return")
        try await checkClearFeedback(library, movie: home)
        signal("probe","PASS • controls auto-hide options (2s observed: \(shortDelay)), pause, menu, never, manual toggle, grid playback, portrait return after queue and grid, clear history persistence and haptic gating, shared clock and symbols, overlay and background playback, manual pause, audio route changes, interruptions, nested mounts, autoplay resume, end clamp, native scene rotation=\(nativeRotation), isolated search, feedback gating, selection, folder playlist switching and resume, shutter and save failure, relative seek, seek bursts and reversal, temporary rate transitions, original-resolution PNG, home contents, media metadata, UIKit picker configuration and callbacks, Documents discovery and refresh, local identity, duplicate prevention, bookmark restore, unmount, search, history, playback, orientation, seek preview, speed, loop, next, stop")
    } catch {
        signal("probe","FAIL • " + error.localizedDescription + " " + String(describing: error))
    }
}
#endif
