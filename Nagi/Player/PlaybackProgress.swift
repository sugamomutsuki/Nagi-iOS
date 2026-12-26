/// The displayed position may be ahead of AVPlayer while a seek is in flight.
/// Only confirmed playback or a successful final user seek may replace a bookmark.
struct PlaybackProgress {
    enum Kind { case preview, manual, automatic }
    struct Seek {
        let seconds: Double
        let kind: Kind
    }
    enum Outcome { case superseded, preview, failed, success }

    var pending: Seek?
    private(set) var confirmed: Double?
    private var savedAt: Double?

    mutating func confirm(_ seconds: Double) {
        confirmed = seconds
    }

    mutating func resolve(_ job: Seek, completed: Bool) -> Outcome {
        guard pending == nil else { return .superseded }
        guard job.kind != .preview else { return .preview }
        guard completed else { return .failed }
        // Automatic resume and replay must wait for playback to advance.
        if job.kind == .manual { confirm(job.seconds) }
        return .success
    }

    mutating func checkpoint(periodic: Bool = false) -> Double? {
        guard let confirmed else { return nil }
        if let savedAt, savedAt == confirmed || (periodic && abs(savedAt - confirmed) < 3) { return nil }
        savedAt = confirmed
        return confirmed
    }
}
