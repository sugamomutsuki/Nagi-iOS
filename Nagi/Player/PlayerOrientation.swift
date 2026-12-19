import SwiftUI
import UIKit

/// The library is portrait-only. A full-screen player can request a different
/// system orientation for its own window, including the Home indicator.
@MainActor
final class NagiOrientationDelegate: NSObject, UIApplicationDelegate {
    private static weak var landscapeWindow: UIWindow?

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        guard let owner = Self.landscapeWindow, window == nil || owner === window else {
            return .portrait
        }
        return .landscape
    }

    static func request(_ landscape: Bool, in window: UIWindow) {
        landscapeWindow = landscape ? window : nil
        var controller = window.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }

        guard let scene = window.windowScene else { return }
        var mask: UIInterfaceOrientationMask = .portrait
        if landscape {
            // UIDevice and UIInterface use opposite landscape names.
            switch UIDevice.current.orientation {
            case .landscapeRight: mask = .landscapeLeft
            case .landscapeLeft: mask = .landscapeRight
            default: mask = .landscape
            }
        }
        // A request can be rejected or silently deferred during presentation.
        // PlayerViewport checks the resulting geometry in either case.
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    static func restorePortrait(in window: UIWindow) {
        request(false, in: window)
        Task { @MainActor [weak window] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let window, landscapeWindow == nil, window.bounds.width > window.bounds.height else { return }
            request(false, in: window)
        }
    }
}

/// Resolve the window hosting the player instead of guessing which scene is active.
private struct PlayerWindowAnchor: UIViewRepresentable {
    @Binding var window: UIWindow?

    final class Anchor: UIView {
        var attached: ((UIWindow) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            Task { @MainActor [weak self] in
                guard let self, let window = self.window else { return }
                self.attached?(window)
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.attached = { window = $0 }
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {}
}

struct PlayerViewport<Content: View>: View {
    let landscape: Bool
    private let content: (CGSize, UIEdgeInsets) -> Content
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var window: UIWindow?
    @State private var fallbackTarget: Bool?
    @State private var fallbackDegrees = 0.0

    init(landscape: Bool, @ViewBuilder content: @escaping (CGSize, UIEdgeInsets) -> Content) {
        self.landscape = landscape
        self.content = content
    }

    private struct Request: Equatable {
        let window: UIWindow?
        let landscape: Bool
        let active: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            let screen = geometry.size
            let nativeLandscape = screen.width > screen.height
            let fallback = nativeLandscape != landscape && fallbackTarget == landscape
            let size = fallback ? CGSize(width: screen.height, height: screen.width) : screen
            let angle = fallback ? fallbackDegrees : 0
            content(size, insets(for: angle))
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(angle))
                .position(x: screen.width / 2, y: screen.height / 2)
                .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: fallback)
        }
        .background(PlayerWindowAnchor(window: $window))
        .ignoresSafeArea()
        .task(id: Request(window: window, landscape: landscape, active: phase == .active)) {
            guard let window, phase == .active else { return }
            for _ in 0..<2 {
                guard !Task.isCancelled else { return }
                NagiOrientationDelegate.request(landscape, in: window)
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                if (window.bounds.width > window.bounds.height) == landscape {
                    fallbackTarget = nil
                    return
                }
            }
            // Preserve manual switching when iOS refuses rotation. Never
            // transform an already rotated scene, even if UIKit finishes late.
            if landscape {
                fallbackDegrees = UIDevice.current.orientation == .landscapeRight ? -90 : 90
            } else {
                fallbackDegrees = window.windowScene?.effectiveGeometry.interfaceOrientation == .landscapeLeft ? 90 : -90
            }
            fallbackTarget = landscape
        }
        .onDisappear {
            if let window { NagiOrientationDelegate.restorePortrait(in: window) }
        }
    }

    private func insets(for angle: Double) -> UIEdgeInsets {
        let safe = window?.safeAreaInsets ?? .zero
        if angle > 0 {
            return UIEdgeInsets(top: safe.right, left: safe.top, bottom: safe.left, right: safe.bottom)
        } else if angle < 0 {
            return UIEdgeInsets(top: safe.left, left: safe.bottom, bottom: safe.right, right: safe.top)
        }
        return safe
    }
}
