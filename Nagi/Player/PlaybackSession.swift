import AVFoundation
import SwiftUI
import Combine

@MainActor
final class PlaybackSession: ObservableObject, Identifiable {
    let id = UUID()
    let player = AVPlayer()
    let subtitles = SubtitleController()
    let queue: [Movie]
    let library: VideoLibrary
    let source: MovieSource?
    let openingPoster: UIImage?
    private var waitingForPresentation = false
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
    private var observers: [NSObjectProtocol] = []
    private var loader: Task<Void, Never>?
    private var seekWorker: Task<Void, Never>?
    private var progress = PlaybackProgress()
    private var sessionActive = false
    private var sceneIsActive = true
    private var resumeOutputs: Set<String>?
    private var messageTimer: Task<Void, Never>?

    #if DEBUG && targetEnvironment(simulator)
    var simulatedOutputIDs: Set<String>?
    #endif

    private var outputIDs: Set<String> {
        #if DEBUG && targetEnvironment(simulator)
        if let simulatedOutputIDs { return simulatedOutputIDs }
        #endif
        return Set(AVAudioSession.sharedInstance().currentRoute.outputs.map {
            $0.portType.rawValue + ":" + $0.uid
        })
    }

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
        // A real audio interruption cancels any pending scene-based resume.
        // We remove this observer before deactivating the session ourselves.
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
        open(movie)
    }

    private func open(_ next: Movie) {
        loader?.cancel()
        statusToken = nil
        seekWorker?.cancel()
        seekWorker = nil
        progress = PlaybackProgress()
        player.pause()
        subtitles.detach()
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
            self.duration = metadata.duration
            let resume = UserDefaults.standard.bool(forKey: NagiKeys.resume) ? self.library.resumeTime(for: next) : 0
            self.statusToken = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem === item, self.errorText == nil else { return }
                    if item.status == .failed {
                        self.fail(item.error?.localizedDescription ?? "无法解码这部影片。")
                    } else if item.status == .readyToPlay && !self.ready {
                        self.ready = true
                        if resume > 0 && resume < self.duration {
                            self.seek(resume, kind: .automatic)
                        } else {
                            self.applyRate()
                        }
                    }
                }
            }
            self.player.replaceCurrentItem(with: item)
            self.subtitles.attach(to: item, movie: self.library.subtitleSource(for: next))
        }
    }

    private func fail(_ text: String) {
        persist()
        ready = false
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
        position = min(duration, max(0, now))
        // A paused clock can still point at an intermediate preview after a failed seek.
        if playing, position > previous, player.timeControlStatus == .playing {
            progress.confirm(position)
            persist(periodic: true)
        }
    }

    private func applyRate() {
        guard sessionActive, !waitingForPresentation, sceneIsActive, ready, !scrubbing, seekWorker == nil, playing else { return }
        let expected = resumeOutputs
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            if expected != nil { pause(); return }
        }
        // A pending load/seek or activating the audio session can change the route
        // after the scene becomes active. Check again just before playback.
        guard playing else { return }
        if let expected {
            guard expected == outputIDs else { pause(); return }
            resumeOutputs = nil
        }
        player.playImmediately(atRate: Float(speed))
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func pause() {
        resumeOutputs = nil
        suspendPlayback()
    }

    private func suspendPlayback() {
        playing = false
        holding = false
        player.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        if ready, !scrubbing, seekWorker == nil, position >= duration,
           progress.confirmed == duration { finished = true }
        persist()
    }

    func toggle() {
        guard ready, sceneIsActive else { return }
        if playing { pause(); return }
        playing = true
        if seekWorker == nil, !scrubbing, finished || position >= duration {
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
        guard ready, !scrubbing, seconds.isFinite else { return }
        let target = min(duration, max(0, position + seconds))
        guard target != position else { return }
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
        pause()
        switch mode {
        case .stop: break
        case .repeatOne:
            playing = true
            seek(0, kind: .automatic)
        case .next:
            if let i = queue.firstIndex(where: { $0.id == movie.id }), i + 1 < queue.count {
                open(queue[i + 1])
            }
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
        // Control Center and Notification Center can leave the scene inactive
        // without backgrounding it. Treat both phases as one continuous pause.
        let active = phase == .active
        guard sessionActive, active != sceneIsActive else { return }
        sceneIsActive = active
        if !active {
            // Keep the original route if a previous resume is still waiting on a seek.
            resumeOutputs = playing && !finished ? (resumeOutputs ?? outputIDs) : nil
            finishScrubIfNeeded()
            suspendPlayback()
            return
        }

        // Route notifications may be missed while the process is suspended.
        guard !finished, errorText == nil, let expected = resumeOutputs,
              !expected.isEmpty, expected == outputIDs else { resumeOutputs = nil; return }
        playing = true
        applyRate()
    }

    func stop() {
        guard sessionActive else { return }
        sessionActive = false
        sceneIsActive = true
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
        subtitles.detach()
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func snapshot(haptics: PlaybackHaptics,
                  save: @escaping @MainActor (URL, CMTime, SubtitleSnapshot?) async throws -> Void = FrameExporter.savePNG) {
        guard ready, !saving else { return }
        let url = movie.url
        let time = player.currentTime()
        let caption = subtitles.snapshot(at: time.seconds)
        saving = true
        haptics.shutter()
        Task {
            defer { saving = false }
            do {
                try await save(url, time, caption)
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
