import SwiftUI
import UIKit

private enum PanelSpace: Hashable { case surface }

private struct PanelControls: PreferenceKey {
    static var defaultValue: [CGRect] { [] }
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func pressablePanel(cornerRadius: CGFloat) -> some View {
        modifier(PanelGlass(cornerRadius: cornerRadius))
    }

    /// Nested controls give their own feedback. Resolve their hit areas in the
    /// panel's coordinates, including scrolling and the rotated player viewport.
    func panelControl() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: PanelControls.self,
                    value: [proxy.frame(in: .named(PanelSpace.surface))])
            }
            .allowsHitTesting(false)
        }
    }
}

private struct PanelGlass: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var controls: [CGRect] = []
    @State private var point = CGPoint.zero
    @State private var pressed = false
    @State private var scrolling = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let motion: Animation = reduced ? .linear(duration: 0.1) : .snappy(duration: 0.24)
        content
            .clipShape(shape)
            .glassEffect(.regular, in: shape)
            .overlay {
                GeometryReader { proxy in
                    let center = UnitPoint(x: point.x / max(1, proxy.size.width),
                                           y: point.y / max(1, proxy.size.height))
                    shape.fill(RadialGradient(colors: [.white.opacity(0.16), .clear],
                                              center: center, startRadius: 0, endRadius: 120))
                    shape.strokeBorder(RadialGradient(colors: [.white.opacity(0.65), .clear],
                                                       center: center, startRadius: 0, endRadius: 170),
                                       lineWidth: 1)
                }
                .transaction { $0.animation = nil }
                .opacity(pressed ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .contentShape(shape)
            .coordinateSpace(name: PanelSpace.surface)
            .onPreferenceChange(PanelControls.self) { controls = $0 }
            .gesture(PanelTouch(excluding: controls) { location in
                guard !scrolling else { return }
                if let location { point = location }
                pressed = location != nil
            })
            .onScrollPhaseChange { _, phase in
                scrolling = phase == .interacting || phase == .decelerating
                if scrolling { pressed = false }
            }
            .scaleEffect(pressed && !reduced ? 1.009 : 1)
            .animation(motion, value: pressed)
    }
}

/// Observe the finger without taking the touch away from scrolling, sliders,
/// or the interactive dismiss gesture. Only test exclusions on touch-down.
private struct PanelTouch: UIGestureRecognizerRepresentable {
    let excluding: [CGRect]
    let update: (CGPoint?) -> Void

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let converter: CoordinateSpaceConverter
        var excluding: [CGRect] = []

        init(converter: CoordinateSpaceConverter) { self.converter = converter }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let location = converter.localLocation
            return !excluding.contains { $0.contains(location) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter)
    }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        context.coordinator.excluding = excluding
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        context.coordinator.excluding = excluding
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed: update(context.converter.localLocation)
        default: update(nil)
        }
    }
}

struct PanelRowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.16 : 0))
                    .padding(.horizontal, -7)
            }
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .panelControl()
    }
}
