@main
struct SeekChecks {
    private struct Clip: Identifiable {
        let id: Int
    }

    private static func checkEndModes() {
        let a = Clip(id: 7), b = Clip(id: 2), c = Clip(id: 5)
        let queue = [a, b, c]
        precondition(EndMode.allCases.map(\.rawValue) == ["stop", "next", "repeatOne", "repeatAll"])
        precondition(EndMode(rawValue: "repeatAll") == .repeatAll)
        precondition(EndMode.stop.action(after: a, in: queue) == .stop)
        precondition(EndMode.repeatOne.action(after: b, in: queue) == .replay)
        for mode in [EndMode.next, .repeatAll] {
            precondition(mode.action(after: a, in: queue) == .open(index: 1, allowResume: true))
            precondition(mode.action(after: b, in: queue) == .open(index: 2, allowResume: true))
            precondition(mode.action(after: a, in: []) == .stop)
            precondition(mode.action(after: c, in: [a, b]) == .stop)
        }
        precondition(EndMode.next.action(after: c, in: queue) == .stop)
        precondition(EndMode.next.action(after: a, in: [a]) == .stop)
        precondition(EndMode.repeatAll.action(after: c, in: queue) == .open(index: 0, allowResume: false))
        precondition(EndMode.repeatAll.action(after: a, in: [a]) == .replay)
        print("PASS • End modes, queue order, resume, wrap to zero and single-item replay")

        let manual = MovieOpening.manual
        precondition(manual.showsLoadingIndicator && manual.ambientFadeDuration == nil && manual.allowResume)
        let playlist = MovieOpening.playlist
        precondition(playlist.allowResume && !playlist.showsLoadingIndicator && playlist.ambientFadeDuration == 1)
        for resume in [true, false] {
            let advance = MovieOpening.autoAdvance(allowResume: resume)
            precondition(!advance.showsLoadingIndicator && advance.ambientFadeDuration == 1)
            precondition(advance.allowResume == resume)
        }
        print("PASS • Initial loading, playlist selection, automatic advance and wrap presentation")
    }

    static func main() {
        checkEndModes()
        var progress = PlaybackProgress()
        let resume = PlaybackProgress.Seek(seconds: 30, kind: .automatic)
        precondition(progress.resolve(resume, completed: true) == .success)
        precondition(progress.checkpoint() == nil)

        progress.confirm(31)
        precondition(progress.checkpoint(periodic: true) == 31)
        progress.confirm(32)
        precondition(progress.checkpoint(periodic: true) == nil)

        // Pausing or closing during a preview or an outstanding skip saves only 32.
        let preview = PlaybackProgress.Seek(seconds: 73, kind: .preview)
        precondition(progress.resolve(preview, completed: true) == .preview)
        let end = PlaybackProgress.Seek(seconds: 90, kind: .manual)
        progress.pending = end
        precondition(progress.checkpoint() == 32)
        progress.pending = nil
        precondition(progress.resolve(end, completed: false) == .failed)
        precondition(progress.confirmed == 32 && progress.checkpoint() == nil)

        // Ignore both success and cancellation of older targets during rapid scrubs.
        let final = PlaybackProgress.Seek(seconds: 55, kind: .manual)
        progress.pending = final
        precondition(progress.resolve(end, completed: true) == .superseded)
        precondition(progress.resolve(preview, completed: false) == .superseded)
        precondition(progress.confirmed == 32 && progress.checkpoint() == nil)
        progress.pending = nil
        precondition(progress.resolve(final, completed: true) == .success)
        precondition(progress.checkpoint() == 55)

        precondition(progress.resolve(end, completed: true) == .success)
        precondition(progress.checkpoint() == 90)
        let replay = PlaybackProgress.Seek(seconds: 0, kind: .automatic)
        precondition(progress.resolve(replay, completed: true) == .success)
        precondition(progress.confirmed == 90 && progress.checkpoint() == nil)
        progress.confirm(0.5)
        precondition(progress.checkpoint(periodic: true) == 0.5)
        // The UI last displayed 12s, but AVPlayer has reached 46s in the background.
        func time(_ clock: Double, display: Double = 12, seeking: Bool = false, finished: Bool = false) -> Double {
            PlaybackProgress.transportTime(clock: clock, position: display, duration: 90,
                                           seeking: seeking, finished: finished)
        }
        precondition(time(46) == 46)
        precondition(time(46, display: 56, seeking: true) == 56)
        precondition(time(46, display: 36, seeking: true) == 36)
        precondition(time(.nan) == 12 && time(.infinity) == 12)
        precondition(time(-0.1) == 0 && time(90.1) == 90 && time(0, finished: true) == 90)
        print("PASS • Background clock, pending skip targets and playback boundaries")
        print("PASS • Confirmed playback, queued seeks, preview, failure, resume and replay")
    }
}
