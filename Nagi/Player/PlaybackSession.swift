import AVFoundation
import SwiftUI
import Combine

@MainActor
final class PlaybackSession: ObservableObject, Identifiable {
    let id = UUID()
    let player = AVPlayer()
    let queue: [Movie]
    let library: VideoLibrary
    let source: MovieSource?
    let openingPoster: UIImage?
    private var waitingForPresentation = false
    private(set) var opening: MovieOpening = .manual
    @Published private(set) var movie: Movie
    @Published private(set) var metadata = MovieMetadata()
    @Published private(set) var duration = 0.0
    @Published private(set) var position = 0.0
    @Published private(set) var playing = false
    @Published private(set) var ready = false
    @Published private(set) var finished = false
    @Published private(set) var scrubbing = false
    @Published private(set) var rate = 1.0
    @Published private(set) var holding = false
    @Published private(set) var landscape = false
    @Published private(set) var errorText: String?
    @Published private(set) var saving = false
    @Published var message: String?
    private var rotationOverride: Bool?
    private var progressToken: Any?
    private var statusToken: NSKeyValueObservation?
    private var timeControlToken: NSKeyValueObservation?
    private var systemPlayback: SystemPlayback?
    private var observers: [NSObjectProtocol] = []
    private var loader: Task<Void, Never>?
    private var seekWorker: Task<Void, Never>?
    private var progress = PlaybackProgress()
    private var sessionActive = false
    private var scenePhase: ScenePhase = .active
    private var messageTimer: Task<Void, Never>?

    init(_ movie: Movie, queue: [Movie], library: VideoLibrary, source: MovieSource? = nil) {
        self.source = source
        let poster = source?.movieID == movie.id ? source?.image : nil
        openingPoster = poster
        self.movie = movie
        self.library = library
        self.queue = queue
        // Posters are already transformed to the video's display orientation.
        // Start the scene request while AVFoundation loads the playback item.
        landscape = Self.wantsLandscape(wide: poster.map { $0.size.width > $0.size.height } ?? false)
        player.actionAtItemEnd = .pause
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    var mode: EndMode {
        EndMode(rawValue: UserDefaults.standard.string(forKey: NagiKeys.mode) ?? "") ?? .stop
    }
    var holdRate: Double { max(1, UserDefaults.standard.double(forKey: NagiKeys.holdRate)) }
    var speed: Double { holding ? holdRate : rate }

    private static func wantsLandscape(wide: Bool) -> Bool {
        let setting = UserDefaults.standard.string(forKey: NagiKeys.orientation)
        return setting == "wide" || (setting != "tall" && wide)
    }

    var orientationKnown: Bool {
        let setting = UserDefaults.standard.string(forKey: NagiKeys.orientation)
        return openingPoster != nil || metadata.width > 0 || errorText != nil ||
            setting == "wide" || setting == "tall"
    }

    func didPresent() {
        guard waitingForPresentation else { return }
        waitingForPresentation = false
        applyRate()
    }

    func start(waitForPresentation: Bool = false) {
        guard !sessionActive else { return }
        waitingForPresentation = waitForPresentation
        sessionActive = true
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        try? audio.setActive(true)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, item === self.player.currentItem, self.playing,
                      !self.scrubbing, self.seekWorker == nil else { return }
                self.didReachEnd()
            }
        })
        observers.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, item === self.player.currentItem else { return }
                self.fail("播放中断。请检查视频文件是否完整。")
            }
        })
        // Losing the audio session is different from opening Control Center.
        // A real interruption or a lost output stays paused until the user plays.
        observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: audio, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: audio, queue: .main) { [weak self] note in
            let value = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if value == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                MainActor.assumeIsolated { self?.pause() }
            }
        })
        progressToken = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timeControlToken = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.syncSystemPlayback() }
        }
        open(movie, via: .manual)
    }

    /// Use the same sorted folder snapshot as auto-advance. Reselecting the
    /// current movie must not reset its position or resume a paused player.
    func selectMovie(id: Movie.ID) -> Bool {
        guard sessionActive, ready, !scrubbing, id != movie.id,
              let next = queue.first(where: { $0.id == id }) else { return false }
        persist()
        open(next, via: .playlist)
        return true
    }

    private func open(_ next: Movie, via origin: MovieOpening) {
        opening = origin
        loader?.cancel()
        statusToken = nil
        seekWorker?.cancel()
        seekWorker = nil
        progress = PlaybackProgress()
        player.pause()
        player.replaceCurrentItem(with: nil)
        movie = next
        errorText = nil
        metadata = MovieMetadata()
        position = 0
        duration = 0
        finished = false
        ready = false
        holding = false
        scrubbing = false
        playing = true
        loader = Task { [weak self] in
            let metadata = await MovieMetadata.load(url: next.url)
            guard !Task.isCancelled, let self else { return }
            self.metadata = metadata
            self.landscape = self.rotationOverride ?? Self.wantsLandscape(wide: metadata.isLandscape)
            let asset = AVURLAsset(url: next.url)
            guard metadata.duration > 0, metadata.width > 0,
                  (try? await asset.load(.isPlayable)) == true else {
                if !Task.isCancelled { self.fail("无法读取这部影片。请检查文件访问权限或视频编码是否受系统支持。") }
                return
            }
            guard !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: asset)
            // Keep the native player from drawing an automatically selected text track.
            let textOutput = AVPlayerItemLegibleOutput()
            textOutput.suppressesPlayerRendering = true
            item.add(textOutput)
            self.duration = metadata.duration
            let shouldResume = origin.allowResume && UserDefaults.standard.bool(forKey: NagiKeys.resume)
            let resume = shouldResume ? self.library.resumeTime(for: next) : 0
            self.statusToken = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem === item, self.errorText == nil else { return }
                    if item.status == .failed {
                        self.fail(item.error?.localizedDescription ?? "无法解码这部影片。")
                    } else if item.status == .readyToPlay && !self.ready {
                        self.ready = true
                        if self.systemPlayback == nil { self.systemPlayback = SystemPlayback(self) }
                        self.systemPlayback?.load(next, duration: self.duration)
                        if resume > 0 && resume < self.duration {
                            self.seek(resume, kind: .automatic)
                        } else {
                            self.applyRate()
                        }
                    }
                }
            }
            self.player.replaceCurrentItem(with: item)
        }
    }

    private func fail(_ text: String) {
        persist()
        ready = false
        systemPlayback = nil
        seekWorker?.cancel()
        seekWorker = nil
        progress.pending = nil
        scrubbing = false
        pause()
        errorText = text
    }

    private func tick() {
        guard ready, !scrubbing, seekWorker == nil, !finished else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        let previous = position
        let current = min(duration, max(0, now))
        // Keep saving progress without redrawing the hidden timeline.
        if scenePhase != .background { position = current }
        // A paused clock can still point at an intermediate preview after a failed seek.
        if playing, current > previous, player.timeControlStatus == .playing {
            progress.confirm(current)
            persist(periodic: true)
        }
    }

    private var transportTime: Double {
        PlaybackProgress.transportTime(clock: player.currentTime().seconds, position: position, duration: duration,
                                       seeking: seekWorker != nil || scrubbing, finished: finished)
    }

    private func syncSystemPlayback() {
        guard sessionActive, ready, let systemPlayback, seekWorker == nil, !scrubbing else { return }
        let moving = playing && player.timeControlStatus == .playing
        systemPlayback.update(elapsed: transportTime, rate: moving ? player.rate : 0, defaultRate: Float(rate))
    }

    private func applyRate() {
        defer { syncSystemPlayback() }
        guard sessionActive, !waitingForPresentation, ready, !scrubbing, seekWorker == nil, playing else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            pause()
            return
        }
        guard playing else { return }
        player.playImmediately(atRate: Float(speed))
        systemPlayback?.activate(foreground: scenePhase == .active)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func pause() {
        playing = false
        holding = false
        player.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        if ready, !scrubbing, seekWorker == nil, position >= duration,
           progress.confirmed == duration { finished = true }
        persist()
        syncSystemPlayback()
    }

    func toggle() {
        guard sessionActive, ready else { return }
        if playing { pause() } else { play() }
    }

    func play() {
        guard sessionActive, ready, !playing else { return }
        playing = true
        if seekWorker == nil, !scrubbing, finished || transportTime >= duration {
            seek(0, kind: .automatic)
        } else {
            applyRate()
        }
    }

    func rotate() {
        landscape.toggle()
        rotationOverride = landscape
    }

    func setRate(_ value: Double) {
        rate = value
        applyRate()
    }

    /// Only changes to the effective rate should trigger tactile feedback.
    @discardableResult
    func hold(_ enabled: Bool) -> Bool {
        guard enabled != holding else { return false }
        if enabled && (!playing || !ready || scrubbing || rate == holdRate) { return false }
        let previous = speed
        holding = enabled
        applyRate()
        return previous != speed
    }

    func skip(_ seconds: Double) {
        guard sessionActive, ready, !scrubbing, seconds.isFinite else { return }
        let start = transportTime
        let target = min(duration, max(0, start + seconds))
        guard target != start else { return }
        seek(target, kind: .manual)
    }

    func seekFromSystem(to seconds: Double) {
        guard sessionActive, ready, !scrubbing, seconds.isFinite else { return }
        let target = min(duration, max(0, seconds))
        guard target != transportTime else { return }
        seek(target, kind: .manual)
    }

    func scrub(to fraction: Double, ended: Bool) {
        guard ready, fraction.isFinite else { return }
        if finished && fraction >= 1 && !scrubbing { return }
        if !scrubbing {
            player.pause()
            holding = false
        }
        scrubbing = !ended
        seek(fraction * duration, kind: ended ? .manual : .preview)
    }

    // One in-flight decode. While the thumb moves, keep only the most recent target.
    // On release the final seek uses zero tolerance and restores the prior play state.
    private func seek(_ seconds: Double, kind: PlaybackProgress.Kind) {
        guard ready, let item = player.currentItem else { return }
        position = min(max(seconds, 0), duration)
        finished = false
        progress.pending = .init(seconds: position, kind: kind)
        guard seekWorker == nil else { return }
        player.pause()
        seekWorker = Task { [weak self] in
            guard let self, !Task.isCancelled, item === self.player.currentItem else { return }
            while let job = self.progress.pending {
                self.progress.pending = nil
                let tolerance = job.kind == .preview ? CMTime(seconds: 0.12, preferredTimescale: 600) : CMTime.zero
                let target = CMTime(seconds: job.seconds, preferredTimescale: 60_000)
                let completed = await self.player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
                guard !Task.isCancelled, item === self.player.currentItem else { return }
                switch self.progress.resolve(job, completed: completed) {
                case .superseded: continue
                case .preview:
                    self.seekWorker = nil
                    return
                case .failed:
                    self.seekWorker = nil
                    let now = self.player.currentTime().seconds
                    self.position = now.isFinite ? min(self.duration, max(0, now)) : (self.progress.confirmed ?? 0)
                    self.pause()
                    self.toast("未能跳转到指定进度，请重试。")
                    return
                case .success: break
                }
            }
            self.seekWorker = nil
            if !self.scrubbing {
                if self.position >= self.duration && self.playing {
                    self.didReachEnd()
                } else {
                    self.finished = self.position >= self.duration
                    self.persist()
                    self.applyRate()
                }
            }
        }
    }

    private func didReachEnd() {
        guard !finished, ready else { return }
        position = duration
        progress.confirm(duration)
        finished = true
        holding = false
        // Only a real stop should publish a pause and reveal the controls.
        // Save the completed movie before open resets progress or seek rewinds.
        switch mode.action(after: movie, in: queue) {
        case .stop:
            pause()
        case .replay:
            persist()
            seek(0, kind: .automatic)
        case .open(let index, let allowResume):
            persist()
            open(queue[index], via: .autoAdvance(allowResume: allowResume))
        }
    }

    private func persist(periodic: Bool = false) {
        guard ready, let time = progress.checkpoint(periodic: periodic) else { return }
        library.record(movie, position: time, duration: duration, finished: time >= duration)
    }

    func finishScrubIfNeeded() {
        if scrubbing { scrub(to: position / max(duration, 0.001), ended: true) }
    }

    func updateScenePhase(_ phase: ScenePhase) {
        guard sessionActive, phase != scenePhase else { return }
        scenePhase = phase
        if phase == .active {
            // Read the running clock without restarting a paused player or seeking.
            tick()
            syncSystemPlayback()
            if playing, player.timeControlStatus == .playing {
                systemPlayback?.activate(foreground: true)
            }
        } else {
            // System overlays can cancel touches without delivering their end events.
            finishScrubIfNeeded()
            hold(false)
            if phase == .background { persist() }
        }
    }

    func stop() {
        guard sessionActive else { return }
        sessionActive = false
        scenePhase = .active
        timeControlToken = nil
        systemPlayback = nil
        pause()
        ready = false
        loader?.cancel()
        seekWorker?.cancel()
        seekWorker = nil
        progress.pending = nil
        messageTimer?.cancel()
        statusToken = nil
        if let progressToken { player.removeTimeObserver(progressToken) }
        progressToken = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func snapshot(haptics: PlaybackHaptics,
                  save: @escaping @MainActor (URL, CMTime) async throws -> Void = FrameExporter.savePNG) {
        guard ready, !saving else { return }
        let url = movie.url
        let time = player.currentTime()
        saving = true
        haptics.shutter()
        Task {
            defer { saving = false }
            do {
                try await save(url, time)
                toast("PNG 已保存到相册")
            } catch {
                guard sessionActive else { return }
                haptics.failure()
                toast(error.localizedDescription)
            }
        }
    }

    private func toast(_ text: String) {
        messageTimer?.cancel()
        message = text
        messageTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled { self?.message = nil }
        }
    }
}
