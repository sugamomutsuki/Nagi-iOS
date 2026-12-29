import Foundation
import NowPlaying
import Observation

/// One local media session follows the player across queue changes. The model
/// never retains the player, so closing the player also removes its controls.
@MainActor
final class SystemPlayback {
    @MainActor @Observable
    fileprivate final class Model: MediaSessionRepresentable {
        let id: String
        var content: (any MediaContentRepresentable)?
        var playbackSnapshot: MediaPlaybackSnapshot?
        let commands: [MediaCommand]

        init(_ playback: PlaybackSession) {
            id = playback.id.uuidString
            commands = [
                .play { [weak playback] in playback?.play() },
                .pause { [weak playback] in playback?.pause() },
                .togglePlayPause { [weak playback] in playback?.toggle() },
                .skipBackward(preferredIntervals: [10]) { [weak playback] seconds in
                    playback?.skip(-seconds)
                },
                .skipForward(preferredIntervals: [10]) { [weak playback] seconds in
                    playback?.skip(seconds)
                },
                .seekToPosition { [weak playback] seconds in
                    playback?.seekFromSystem(to: seconds)
                }
            ]
        }
    }

    private let model: Model
    private let session: MediaSession<Model>
    private var activation: Task<Void, Never>?

    init(_ playback: PlaybackSession) {
        let model = Model(playback)
        self.model = model
        session = MediaSession(model)
    }

    deinit { activation?.cancel() }

    func load(_ movie: Movie, duration: TimeInterval) {
        let key = movie.posterCacheKey
        model.content = MovieContent(id: key, title: movie.name, duration: .finite(duration),
            artwork: Artwork(id: key) { size in
                let image = try await movie.posterArtwork(fitting: size)
                return try ArtworkRepresentation(cgImage: image)
            })
    }

    // A timestamp lets iOS advance the clock without publishing every video tick.
    func update(elapsed: TimeInterval, rate: Float, defaultRate: Float) {
        model.playbackSnapshot = MediaPlaybackSnapshot(
            state: rate > 0 && rate.isFinite ? .playing(rate: rate) : .paused,
            defaultPlaybackRate: defaultRate.isFinite && defaultRate > 0 ? defaultRate : 1,
            elapsedTime: elapsed, timestamp: .now
        )
    }

    func activate(foreground: Bool) {
        guard activation == nil, !session.isApplicationPrimary || (foreground && !session.isSystemPrimary) else { return }
        activation = Task { [weak self, weak session] in
            defer { self?.activation = nil }
            guard let session, !Task.isCancelled else { return }
            if !session.isApplicationPrimary {
                try? await session.requestToBecomeApplicationPrimary()
            }
            if foreground, !Task.isCancelled, !session.isSystemPrimary {
                try? await session.requestToBecomeSystemPrimary()
            }
        }
    }
}
