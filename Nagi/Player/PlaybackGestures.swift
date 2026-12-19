import SwiftUI
import UIKit

/// Lives behind the controls, so touches on buttons or the timeline never seek twice.
struct PlaybackGestures: UIViewRepresentable {
    let singleTap: () -> Void
    let doubleTap: (Int) -> Void
    let drag: (CGFloat, Bool) -> Void
    let hold: (Bool) -> Void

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
            guard gesture is UITapGestureRecognizer, let view = gesture.view else { return true }
            // After a successful edge double-tap, each additional tap on that side
            // should act immediately without waiting for a second tap to fail.
            let continuation: Bool
            if let recentSkip, ProcessInfo.processInfo.systemUptime - recentSkip.time < 0.6,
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
            return abs(delta.x) > abs(delta.y) * 1.2
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            if gesture === single {
                actions.singleTap()
                return
            }
            let direction = zone(gesture.location(in: view).x, in: view)
            if direction != 0 {
                recentSkip = (direction, ProcessInfo.processInfo.systemUptime)
            }
            actions.doubleTap(direction)
        }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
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

/// Insert with a new identity for each tap, including repeated jumps.
struct SeekFeedback: View {
    let direction: Int
    let seconds: Int
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation) { context in
                let elapsed = max(0, context.date.timeIntervalSince(start))
                feedback(size: proxy.size, elapsed: elapsed)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func feedback(size: CGSize, elapsed: TimeInterval) -> some View {
        let opacity = max(0, min(1, elapsed / 0.07, (0.68 - elapsed) / 0.18))
        let progress: CGFloat = reduceMotion ? 1 : min(1, CGFloat(elapsed) / 0.33)
        let radius = max(size.height * 0.85, size.width * 0.53)
        let inset = size.width * (0.285 + 0.045 * progress) - radius
        let x = size.width * (direction < 0 ? 0.17 : 0.83)
        return ZStack {
            if direction == 0 {
                Image(systemName: playing ? "play.fill" : "pause.fill")
                    .font(.system(size: 32, weight: .bold))
                    .frame(width: 76, height: 76)
                    .background(.black.opacity(0.4), in: Circle())
                    .scaleEffect(0.95 + 0.05 * progress)
            } else {
                Circle()
                    .fill(.white.opacity(0.13))
                    .frame(width: radius * 2, height: radius * 2)
                    .position(x: direction < 0 ? inset : size.width - inset, y: size.height / 2)
                arrows(elapsed)
                    .position(x: x, y: size.height / 2)
            }
        }
        .foregroundStyle(.white)
        .frame(width: size.width, height: size.height)
        .opacity(opacity)
    }

    private func arrows(_ elapsed: TimeInterval) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: -2) {
                ForEach(0..<3, id: \.self) { i in
                    let order = direction > 0 ? i : 2 - i
                    let peak = 0.11 + 0.10 * Double(order)
                    let pulse = max(0, 1 - abs(elapsed - peak) / 0.16)
                    Image(systemName: direction > 0 ? "chevron.right" : "chevron.left")
                        .font(.system(size: 19, weight: .heavy))
                        .opacity(reduceMotion ? 1 : 0.48 + 0.52 * pulse)
                }
            }
            Text("\(abs(seconds)) 秒")
                .font(.system(size: 15, weight: .semibold)).monospacedDigit()
        }
        .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
    }
}
