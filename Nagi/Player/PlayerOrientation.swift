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

/// Keep the browser laid out in portrait behind the movie, even if the
/// system temporarily defers the return request. Never rebuild its navigation.
struct PortraitLibraryLayout: ViewModifier {
    @State private var window: UIWindow?

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let wide = size.width > size.height
            let left = window?.windowScene?.effectiveGeometry.interfaceOrientation == .landscapeLeft
            content
                .frame(width: wide ? size.height : size.width, height: wide ? size.width : size.height)
                .rotationEffect(.degrees(wide ? (left ? 90 : -90) : 0))
                .position(x: size.width / 2, y: size.height / 2)
        }
        .background(PlayerWindowAnchor(window: $window))
    }
}

/// Keep one AVPlayerLayer through opening and closing. Size the canvas for its
/// final orientation up front, so UIKit rotates it without a second aspect jump.
struct PlayerViewport<Content: View>: View {
    @ObservedObject var session: PlaybackSession
    @Binding var presented: Bool
    let closing: Bool
    let onClose: () -> Void
    @ViewBuilder let content: (CGSize, UIEdgeInsets) -> Content
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var window: UIWindow?
    @State private var fallbackTarget: Bool?
    @State private var fallbackDegrees = 0.0
    @State private var target: CGRect?
    @State private var expanded = false
    @State private var covered = false
    @State private var visible = false

    private struct Request: Equatable {
        let window: UIWindow?
        let landscape: Bool
        let known: Bool
        let active: Bool
        let closing: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            let screen = geometry.size
            let mismatch = (screen.width > screen.height) != session.landscape
            let fallback = mismatch && fallbackTarget == session.landscape
            let swap = mismatch && (!presented || closing || fallback)
            let size = swap ? CGSize(width: screen.height, height: screen.width) : screen
            let angle = fallback ? fallbackDegrees : 0
            ZStack {
                Color.black.opacity(covered ? 1 : 0)
                content(size, insets(for: angle))
                    .frame(width: size.width, height: size.height)
                    .modifier(PosterZoom(size: size, screen: screen, aspect: aspect,
                                         target: expanded ? nil : target))
                    .rotationEffect(.degrees(angle))
                    .opacity(visible ? 1 : 0)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: fallback)
            }
            .frame(width: screen.width, height: screen.height)
            .clipped()
        }
        .background(PlayerWindowAnchor(window: $window))
        .ignoresSafeArea()
        .task(id: Request(window: window, landscape: session.landscape,
                          known: session.orientationKnown, active: phase == .active, closing: closing)) {
            guard let window, phase == .active else { return }
            do {
                if closing {
                    try await close(in: window)
                } else if !presented {
                    try await open(in: window)
                } else {
                    try await rotate(to: session.landscape, in: window)
                }
            } catch { /* Superseded by a new orientation, scene phase or dismissal. */ }
        }
        .onDisappear {
            if let window, !session.subtitles.isPickingFile { NagiOrientationDelegate.restorePortrait(in: window) }
        }
    }

    private var aspect: CGFloat {
        if session.metadata.width > 0, session.metadata.height > 0 {
            return CGFloat(session.metadata.width) / CGFloat(session.metadata.height)
        }
        if let size = session.openingPoster?.size, size.height > 0 { return size.width / size.height }
        return 16.0 / 9
    }

    private func open(in window: UIWindow) async throws {
        // Without a cached poster, give metadata a head start. Never strand the
        // close button if a file provider is slow or the selected movie is bad.
        if !session.orientationKnown { try await Task.sleep(for: .milliseconds(250)) }
        let duration = reduceMotion ? 0.16 : 0.40
        if !expanded {
            target = reduceMotion ? nil : session.source?.visibleFrame(for: session.movie, in: window)
            visible = target != nil && session.openingPoster != nil
            try await Task.sleep(for: .milliseconds(16))
            withAnimation(.easeOut(duration: 0.11)) { covered = true }
            withAnimation(.timingCurve(0.22, 0.78, 0.22, 1, duration: duration)) {
                expanded = true
                visible = true
            }
        }
        let finish = ContinuousClock.now + .seconds(duration)
        // Darken the library before its tab bar and navigation stacks reflow.
        if session.landscape { try await Task.sleep(for: .milliseconds(105)) }
        try await rotate(to: session.landscape, in: window)
        try await Task.sleep(until: finish, clock: .continuous)
        try Task.checkCancellation()
        presented = true
        target = nil
    }

    private func close(in window: UIWindow) async throws {
        // Leave the frozen movie above the library during the system rotation.
        // UIKit publishes the new bounds before the rotation animation finishes.
        let portrait = try await requestGeometry(false, in: window)
        try Task.checkCancellation()
        window.layoutIfNeeded()
        target = portrait && !reduceMotion ? session.source?.visibleFrame(for: session.movie, in: window) : nil
        let duration = reduceMotion ? 0.16 : 0.38
        let finish = ContinuousClock.now + .seconds(duration)
        withAnimation(.timingCurve(0.24, 0.74, 0.25, 1, duration: duration)) {
            fallbackTarget = nil
            expanded = false
        }
        // Overlap the fade with the last part of the zoom. Do not expose a
        // landscape layout if the system deferred portrait under rotation lock.
        let delay = reduceMotion ? 0.0 : 0.16
        withAnimation(.easeOut(duration: 0.15).delay(delay)) { covered = false }
        withAnimation(.easeOut(duration: 0.15).delay(target == nil ? delay : 0.23)) { visible = false }
        try await waitForRotation(in: window)
        try await Task.sleep(until: finish, clock: .continuous)
        try Task.checkCancellation()
        onClose()
    }

    private func rotate(to landscape: Bool, in window: UIWindow) async throws {
        let matched = try await requestGeometry(landscape, in: window)
        try Task.checkCancellation()
        if matched {
            fallbackTarget = nil
            try await waitForRotation(in: window)
        } else {
            // Preserve manual switching under orientation lock. The geometry
            // check in body also disarms the fallback if UIKit finishes late.
            fallbackDegrees = landscape
                ? (UIDevice.current.orientation == .landscapeRight ? -90 : 90)
                : (window.windowScene?.effectiveGeometry.interfaceOrientation == .landscapeLeft ? 90 : -90)
            fallbackTarget = landscape
            if !reduceMotion { try await Task.sleep(for: .milliseconds(280)) }
        }
    }

    private func requestGeometry(_ landscape: Bool, in window: UIWindow) async throws -> Bool {
        for _ in 0..<2 {
            try Task.checkCancellation()
            NagiOrientationDelegate.request(landscape, in: window)
            for _ in 0..<22 {
                try await Task.sleep(for: .milliseconds(16))
                if (window.bounds.width > window.bounds.height) == landscape { return true }
            }
        }
        return false
    }

    private func waitForRotation(in window: UIWindow) async throws {
        // Bound the wait in case an unrelated controller is being presented.
        for _ in 0..<32 {
            guard window.rootViewController?.transitionCoordinator != nil else { return }
            try await Task.sleep(for: .milliseconds(16))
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

/// Crop an aspect-fit video to the aspect-fill thumbnail without stretching it.
private struct PosterZoom: ViewModifier {
    let size: CGSize
    let screen: CGSize
    let aspect: CGFloat
    let target: CGRect?

    func body(content: Content) -> some View {
        let pictureWidth = max(1, min(size.width, size.height * aspect))
        let scale = target.map { max($0.width, $0.height * aspect) / pictureWidth } ?? 1
        let width = target.map { $0.width / scale } ?? size.width
        let height = target.map { $0.height / scale } ?? size.height
        let radius: CGFloat = target.map { $0.width < 125 ? 9 : 13 } ?? 0
        content
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: radius / scale, style: .continuous))
            .scaleEffect(scale)
            .offset(x: (target?.midX ?? screen.width / 2) - screen.width / 2,
                    y: (target?.midY ?? screen.height / 2) - screen.height / 2)
    }
}
