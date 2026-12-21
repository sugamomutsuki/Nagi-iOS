import SwiftUI
import UIKit

/// All input is a displacement from the starting position. Never seek to the touch coordinate.
struct SeekOrigin {
    let start: Double
    let duration: Double
    let width: CGFloat
    let onTimeline: Bool

    func target(_ translation: CGFloat) -> Double {
        let span = onTimeline ? duration : min(duration, 90, max(30, duration * 0.08))
        return min(duration, max(0, start + Double(translation / max(1, width)) * span))
    }
}

@MainActor
final class PlaybackHaptics {
    private lazy var impact = UIImpactFeedbackGenerator(style: .light)
    private lazy var edge = UIImpactFeedbackGenerator(style: .medium)
    private lazy var tick = UISelectionFeedbackGenerator()
    private lazy var notification = UINotificationFeedbackGenerator()
    private var lastTick: TimeInterval = 0
    private var lastBucket = 0
    private var atEdge = false

    private var enabled: Bool { UserDefaults.standard.bool(forKey: NagiKeys.haptics) }

    enum Signal: Equatable {
        case selection, landmark, success, shutter, failure
        case temporaryRate(entering: Bool)
    }

    #if DEBUG && targetEnvironment(simulator)
    var observeSignal: ((Signal) -> Void)?
    #endif

    private func send(_ signal: Signal) {
        guard enabled else { return }
        #if DEBUG && targetEnvironment(simulator)
        if let observeSignal { observeSignal(signal); return }
        #endif
        switch signal {
        case .selection: tick.selectionChanged()
        case .landmark: edge.impactOccurred(intensity: 0.72)
        case .success: notification.notificationOccurred(.success)
        case .shutter: edge.impactOccurred()
        case .failure: notification.notificationOccurred(.error)
        case .temporaryRate(let entering):
            // Retain two textures and match both to the original entry intensity.
            let generator = entering ? edge : impact
            generator.impactOccurred(intensity: 0.76)
        }
    }

    func selection() { send(.selection) }
    func landmark() { send(.landmark) }
    func success() { send(.success) }
    func shutter() { send(.shutter) }
    func failure() { send(.failure) }

    // Only user writes should tick. Observing shared settings would also fire
    // when the same preference is updated from another screen.
    func choice<Value: Equatable>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: { value in
            guard value != binding.wrappedValue else { return }
            binding.wrappedValue = value
            self.selection()
        })
    }

    func playbackToggle() {
        guard enabled else { return }
        impact.impactOccurred(intensity: 0.72)
    }

    func temporaryRate(entering: Bool) {
        send(.temporaryRate(entering: entering))
    }

    func skip(toEdge: Bool) {
        guard enabled else { return }
        if toEdge { edge.impactOccurred() } else { impact.impactOccurred() }
    }

    func begin() {
        lastBucket = 0
        atEdge = false
        lastTick = ProcessInfo.processInfo.systemUptime
        guard enabled else { return }
        impact.impactOccurred(intensity: 0.62)
        tick.prepare()
    }

    func update(_ seconds: Double, from origin: SeekOrigin, ended: Bool) {
        guard enabled else { return }
        let boundary = seconds <= 0 || seconds >= origin.duration
        let now = ProcessInfo.processInfo.systemUptime
        let bucket = Int((seconds - origin.start) / 10)
        if boundary && !atEdge {
            edge.impactOccurred()
            lastTick = now
        } else if ended && !boundary {
            impact.impactOccurred(intensity: 0.75)
        } else if !boundary && bucket != lastBucket && now - lastTick >= 0.115 {
            tick.selectionChanged()
            tick.prepare()
            lastTick = now
        }
        atEdge = boundary
        lastBucket = bucket
    }
}

struct GlassPress: ButtonStyle {
    var round = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background {
                if round {
                    Circle().fill(.white.opacity(pressed ? 0.17 : 0))
                } else {
                    Capsule().fill(.white.opacity(pressed ? 0.19 : 0))
                }
            }
            .scaleEffect(pressed && !reduced ? 1.065 : 1)
            .animation(reduced ? .linear(duration: 0.12) : .snappy(duration: 0.21), value: pressed)
    }
}

struct TimelineBar: View {
    @ObservedObject var session: PlaybackSession
    let haptics: PlaybackHaptics
    let onInteraction: () -> Void
    @AppStorage(NagiKeys.remaining) private var remaining = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var dragging = false
    @State private var origin: SeekOrigin?
    @Namespace private var timelineSpace
    @State private var highlight = CGPoint.zero

    // The drag stays in the fixed timeline space as the glass lifts and grows.
    static func highlightCenter(at point: CGPoint, in rect: CGRect) -> UnitPoint {
        UnitPoint(
            x: min(1, max(0, (point.x - rect.minX) / max(1, rect.width))),
            y: min(1, max(0, (point.y - rect.minY) / max(1, rect.height)))
        )
    }

    var body: some View {
        GeometryReader { box in
            let active = session.scrubbing
            let shape = Capsule()
            let clock = MovieClock(duration: session.duration, position: session.position)
            HStack(spacing: 10) {
                Text(clock.elapsed).layoutPriority(1)
                Capsule().fill(.white.opacity(0.34))
                    .overlay(alignment: .leading) {
                        GeometryReader { track in
                            Capsule().fill(.white)
                                .frame(width: track.size.width * min(1, max(0, session.position / max(0.001, session.duration))))
                        }
                    }
                    .frame(height: active ? 11 : 7)
                    .accessibilityElement()
                    .accessibilityLabel("播放进度")
                    .accessibilityValue(clock.elapsed)
                    .accessibilityAdjustableAction { direction in
                        session.skip(direction == .increment ? 10 : -10)
                        onInteraction()
                    }
                Text(remaining ? "−" + clock.remaining : clock.total)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !dragging, origin == nil, !session.scrubbing else { return }
                        remaining.toggle()
                        onInteraction()
                        haptics.selection()
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("切换剩余时间和总时长")
                    .layoutPriority(1)
            }
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 15)
            .frame(width: box.size.width, height: 44)
            .overlay {
                GeometryReader { surface in
                    let rect = surface.frame(in: .named(timelineSpace))
                    let center = Self.highlightCenter(at: highlight, in: rect)
                    shape.fill(RadialGradient(colors: [.white.opacity(0.25), .clear],
                        center: center, startRadius: 0, endRadius: 86))
                        .transaction { $0.animation = nil }
                }
                .opacity(origin == nil ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .glassEffect(.regular.interactive(), in: shape)
            .scaleEffect(x: active && !reduced ? 1.022 : 1, y: active && !reduced ? 1.105 : 1)
            .offset(y: active && !reduced ? -3 : 0)
            .animation(reduced ? nil : .snappy(duration: 0.23), value: active)
            .contentShape(shape)
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(timelineSpace))
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { move($0, width: box.size.width, ended: false) }
                .onEnded { move($0, width: box.size.width, ended: true) })
            .onChange(of: dragging) { _, down in
                if !down, origin != nil {
                    origin = nil
                    session.finishScrubIfNeeded()
                }
            }
            .onChange(of: session.scrubbing) { _, active in if !active { origin = nil } }
        }
        .frame(height: 44)
        .coordinateSpace(.named(timelineSpace))
    }

    private func move(_ drag: DragGesture.Value, width: CGFloat, ended: Bool) {
        guard session.ready, session.duration > 0 else { return }
        if origin == nil {
            guard !session.scrubbing, abs(drag.translation.width) > abs(drag.translation.height) else { return }
            // Reserve the two time labels, while allowing the entire capsule to accept a pan.
            let labels: CGFloat = MovieClock.durationSeconds(session.duration) >= 3600 ? 160 : 136
            let initial = SeekOrigin(start: session.position, duration: session.duration,
                                     width: max(width * 0.5, width - labels), onTimeline: true)
            guard initial.target(drag.translation.width) != initial.start else { return }
            origin = initial
            haptics.begin()
        }
        guard let initial = origin else { return }
        highlight = drag.location
        let target = initial.target(drag.translation.width)
        haptics.update(target, from: initial, ended: ended)
        if ended { origin = nil }
        session.scrub(to: target / initial.duration, ended: ended)
    }
}
