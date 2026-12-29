@main
struct SeekChecks {
    static func main() {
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
