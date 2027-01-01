/// How the movie was opened, independent of subsequent playback mode changes.
enum MovieOpening: Equatable {
    case manual
    case playlist
    case autoAdvance(allowResume: Bool)

    var showsLoadingIndicator: Bool { self == .manual }
    var ambientFadeDuration: Double? { self == .manual ? nil : 1.0 }

    var allowResume: Bool {
        if case .autoAdvance(let resume) = self { return resume }
        return true
    }
}

enum EndMode: String, CaseIterable {
    // Raw values are shared by Settings and the player via player.mode.
    case stop, next, repeatOne, repeatAll

    var title: String {
        switch self {
        case .stop: "播完暂停"
        case .next: "连续播放"
        case .repeatOne: "单片循环"
        case .repeatAll: "列表循环"
        }
    }

    var icon: String {
        switch self {
        case .stop: "pause.circle"
        case .next: "forward.end"
        case .repeatOne: "repeat.1"
        case .repeatAll: "repeat"
        }
    }

    enum Action: Equatable {
        case stop, replay
        case open(index: Int, allowResume: Bool)
    }

    func action<Item: Identifiable>(after item: Item, in queue: [Item]) -> Action {
        switch self {
        case .stop: return .stop
        case .repeatOne: return .replay
        case .next, .repeatAll:
            guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return .stop }
            if index + 1 < queue.count { return .open(index: index + 1, allowResume: true) }
            guard self == .repeatAll else { return .stop }
            // Keep a single movie loaded. A new lap always starts at time zero.
            return queue.count == 1 ? .replay : .open(index: 0, allowResume: false)
        }
    }
}
