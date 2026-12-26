import SwiftUI
import UIKit
import Combine

/// One override per player, including across rotations and continuous playback.
@MainActor
final class PlaybackBrightness: ObservableObject {
    @Published private(set) var percent: Int?
    @Published private(set) var isAdjusting = false
    private var adjustment: (screen: UIScreen, original: CGFloat, applied: CGFloat)?
    private var dragLevel: CGFloat?
    private var hideTask: Task<Void, Never>?

    // Respect later changes made outside the player, e.g. in Control Center.
    private var stillApplied: Bool {
        guard let adjustment else { return false }
        return abs(adjustment.screen.brightness - adjustment.applied) < 0.005
    }

    func begin(on screen: UIScreen) {
        hideTask?.cancel()
        if let adjustment, adjustment.screen !== screen { restore() }
        let level = screen.brightness
        if !stillApplied { adjustment = (screen, level, level) }
        dragLevel = level
        isAdjusting = true
    }

    func move(by delta: CGFloat) {
        guard let dragLevel, let adjustment else { return }
        let level = min(1, max(0, dragLevel + delta))
        if level != dragLevel {
            adjustment.screen.brightness = level
            self.adjustment?.applied = level
            self.dragLevel = level
        }
        let value = Int((level * 100).rounded())
        if percent != value { percent = value }
    }

    func end() {
        guard dragLevel != nil else { return }
        dragLevel = nil
        isAdjusting = false
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            self?.percent = nil
        }
    }

    func cancel() {
        hideTask?.cancel()
        dragLevel = nil
        if isAdjusting { isAdjusting = false }
        if percent != nil { percent = nil }
    }

    func restore() {
        cancel()
        if let adjustment, stillApplied, adjustment.original != adjustment.applied {
            adjustment.screen.brightness = adjustment.original
        }
        adjustment = nil
    }
}

/// Lives behind the controls, so touches on buttons or the timeline never seek twice.
struct PlaybackGestures: UIViewRepresentable {
    let singleTap: () -> Void
    let doubleTap: (Int) -> Bool
    let drag: (CGFloat, Bool) -> Void
    let hold: (Bool) -> Void
    let brightness: PlaybackBrightness?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = false
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.actions = self
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.finishInteraction()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var actions: PlaybackGestures
        private let single = UITapGestureRecognizer()
        private let double = UITapGestureRecognizer()
        private let followUp = UITapGestureRecognizer()
        private let pan = UIPanGestureRecognizer()
        private let press = UILongPressGestureRecognizer()
        private var recentSkip: (direction: Int, time: TimeInterval)?
        private var beganOnLeft = false
        private var brightnessPan: PlaybackBrightness?
        private var dragging: CGFloat?
        private var holding = false

        init(_ actions: PlaybackGestures) { self.actions = actions }

        func install(on view: UIView) {
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            for tap in [single, double, followUp] {
                tap.addTarget(self, action: #selector(tapped(_:)))
            }
            pan.maximumNumberOfTouches = 1
            pan.addTarget(self, action: #selector(panned(_:)))
            press.minimumPressDuration = 0.34
            press.allowableMovement = 10
            press.addTarget(self, action: #selector(pressed(_:)))
            for recognizer: UIGestureRecognizer in [single, double, followUp, pan, press] {
                recognizer.delegate = self
                view.addGestureRecognizer(recognizer)
            }
        }

        private func zone(_ x: CGFloat, in view: UIView) -> Int {
            let third = view.bounds.width / 3
            if x < third { return -1 }
            return x > 2 * third ? 1 : 0
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gesture === pan, let view = pan.view {
                beganOnLeft = touch.location(in: view).x < view.bounds.midX
            }
            guard gesture is UITapGestureRecognizer, let view = gesture.view else { return true }
            // After a successful edge double-tap, each additional tap on that side
            // should act immediately without waiting for a second tap to fail.
            let continuation: Bool
            if let recentSkip, ProcessInfo.processInfo.systemUptime - recentSkip.time < PlaybackFeedback.tapWindow,
               zone(touch.location(in: view).x, in: view) == recentSkip.direction {
                continuation = true
            } else {
                recentSkip = nil
                continuation = false
            }
            return gesture === followUp ? continuation : !continuation
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === pan else { return true }
            // Both direction and translation must be in the video view's local
            // axes, including when the scene declines a landscape request.
            let travel = pan.translation(in: pan.view)
            let delta = travel == .zero ? pan.velocity(in: pan.view) : travel
            // Choose once. Crossing the midpoint or turning must never switch actions.
            brightnessPan = nil
            if abs(delta.x) > abs(delta.y) * 1.2 { return true }
            guard beganOnLeft, abs(delta.y) > abs(delta.x) * 1.2,
                  let brightness = actions.brightness else { return false }
            brightnessPan = brightness
            return true
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            if gesture === single {
                actions.singleTap()
                return
            }
            let direction = zone(gesture.location(in: view).x, in: view)
            if actions.doubleTap(direction), direction != 0 {
                recentSkip = (direction, ProcessInfo.processInfo.systemUptime)
            } else {
                recentSkip = nil
            }
        }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
            if let brightnessPan {
                switch gesture.state {
                case .began, .changed, .ended:
                    guard let view = gesture.view else { return }
                    if gesture.state == .began {
                        recentSkip = nil
                        guard let screen = view.window?.windowScene?.screen else { return }
                        brightnessPan.begin(on: screen)
                    }
                    // Incremental travel lets the finger reverse immediately at either limit.
                    let dy = gesture.translation(in: view).y
                    gesture.setTranslation(.zero, in: view)
                    brightnessPan.move(by: -dy / max(1, view.bounds.height * 0.65))
                    if gesture.state == .ended { finishInteraction() }
                case .cancelled, .failed: finishInteraction()
                default: break
                }
                return
            }
            switch gesture.state {
            case .began, .changed:
                recentSkip = nil
                let x = gesture.translation(in: gesture.view).x
                dragging = x
                actions.drag(x, false)
            case .ended:
                dragging = gesture.translation(in: gesture.view).x
                finishInteraction()
            case .cancelled, .failed:
                if dragging != nil { finishInteraction() }
            default: break
            }
        }

        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                recentSkip = nil
                holding = true
                actions.hold(true)
            case .ended, .cancelled, .failed:
                if holding { finishInteraction() }
            default: break
            }
        }

        func finishInteraction() {
            recentSkip = nil
            brightnessPan?.end()
            brightnessPan = nil
            if let x = dragging {
                dragging = nil
                actions.drag(x, true)
            }
            if holding {
                holding = false
                actions.hold(false)
            }
        }
    }
}

/// Preserve the original timestamps of in-flight chevrons when the next tap arrives.
struct PlaybackFeedback {
    struct Pulse: Identifiable {
        let id = UUID()
        let time: TimeInterval
    }
    static let tapWindow: TimeInterval = 0.6
    static let arrowLifetime: TimeInterval = 0.65

    let direction: Int
    let started: TimeInterval
    let latest: Pulse
    let pulses: [Pulse]
    private let distance: Double

    var seconds: Int { direction == 0 ? 0 : max(1, Int(distance.rounded())) }
    var lifetime: TimeInterval { direction == 0 ? 0.6 : 0.72 }

    init(direction: Int, distance: Double = 0, after previous: PlaybackFeedback? = nil,
         now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.direction = direction
        let pulse = Pulse(time: now)
        latest = pulse
        if let previous, direction != 0, direction == previous.direction,
           now - previous.latest.time < Self.tapWindow {
            started = previous.started
            self.distance = previous.distance + abs(distance)
            pulses = previous.pulses.filter { now - $0.time < Self.arrowLifetime } + [pulse]
        } else {
            started = now
            self.distance = abs(distance)
            pulses = direction == 0 ? [] : [pulse]
        }
    }
}

/// The controls show the next action. Double-tap feedback shows the action just taken.
struct PlayerControlIcon: View {
    let symbol: String
    let diameter: CGFloat
    let fontSize: CGFloat
    var weight: Font.Weight = .medium

    static func playPause(showPlay: Bool) -> Self {
        Self(symbol: showPlay ? "play.fill" : "pause.fill", diameter: 92, fontSize: 41, weight: .bold)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: fontSize, weight: weight))
            .frame(width: diameter, height: diameter)
    }
}

struct SeekFeedback: View {
    let event: PlaybackFeedback
    let playing: Bool
    let progress: Double
    let side: CGFloat
    let bottom: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation) { _ in
                let now = ProcessInfo.processInfo.systemUptime
                let age = max(0, now - event.latest.time)
                if event.direction == 0 {
                    center(age: age)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                } else {
                    sideFeedback(size: proxy.size, now: now)
                        .opacity(min(1, max(0, (now - event.started) / 0.06),
                                     max(0, (event.lifetime - age) / 0.16)))
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func center(age: TimeInterval) -> some View {
        let appear = min(1, age / 0.16)
        let exit = min(1, max(0, (age - 0.38) / 0.22))
        let scale = 1 - 0.10 * (1 - appear) * (1 - appear) + 0.05 * exit
        return PlayerControlIcon.playPause(showPlay: playing)
            .foregroundStyle(.white)
            .glassEffect(.regular, in: .circle)
            .scaleEffect(reduceMotion ? 1 : CGFloat(scale))
            .opacity(min(1, age / 0.09) * (1 - exit))
    }

    private func sideFeedback(size: CGSize, now: TimeInterval) -> some View {
        let forward = event.direction > 0
        let travel: CGFloat = min(50, max(34, size.width * 0.062))
        return ZStack(alignment: .bottom) {
            HStack(spacing: 8) {
                if !forward { arrows(now: now, travel: travel) }
                Text((forward ? "+" : "−") + String(event.seconds))
                    .font(.system(size: 17, weight: .semibold)).monospacedDigit()
                if forward { arrows(now: now, travel: travel) }
            }
            .environment(\.layoutDirection, .leftToRight)
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
            .position(x: size.width * (forward ? 0.825 : 0.175), y: size.height / 2)
            Capsule().fill(.white.opacity(0.28))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white)
                        .frame(width: max(0, size.width - 2 * side) * CGFloat(min(1, max(0, progress))))
                }
                .frame(height: 3)
                .padding(.horizontal, side)
                .padding(.bottom, bottom)
        }
        .frame(width: size.width, height: size.height)
    }

    private func arrows(now: TimeInterval, travel: CGFloat) -> some View {
        let symbol = event.direction > 0 ? "chevron.right" : "chevron.left"
        return ZStack {
            if reduceMotion {
                Image(systemName: symbol)
            } else {
                ForEach(event.pulses) { pulse in
                    let t = min(1, max(0, (now - pulse.time) / PlaybackFeedback.arrowLifetime))
                    let x = CGFloat(event.direction) * travel * CGFloat(0.5 - (1 - t) * (1 - t))
                    Image(systemName: symbol)
                        .offset(x: x)
                        .opacity(min(1, t / 0.09, (1 - t) / 0.33))
                }
            }
        }
        .font(.system(size: 16, weight: .bold))
        .frame(width: reduceMotion ? 16 : travel + 16, height: 22)
    }
}
