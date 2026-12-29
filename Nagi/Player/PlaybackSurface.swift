import AVFoundation
import CoreImage
import CoreVideo
import SwiftUI
import UIKit

/// The foreground always uses the original AVPlayerLayer, including during seeks.
struct PlaybackSurface: UIViewRepresentable {
    let session: PlaybackSession
    let ambient: Bool
    @Binding var hasFrame: Bool

    func makeUIView(context: Context) -> MovieCanvas {
        let canvas = MovieCanvas(frame: .zero)
        canvas.onFirstFrame = { [binding = $hasFrame] in
            withAnimation(.easeOut(duration: 0.16)) { binding.wrappedValue = true }
        }
        canvas.configure(session: session, ambient: ambient)
        return canvas
    }

    func updateUIView(_ canvas: MovieCanvas, context: Context) {
        canvas.configure(session: session, ambient: ambient)
    }

    static func dismantleUIView(_ canvas: MovieCanvas, coordinator: ()) {
        canvas.onFirstFrame = nil
        canvas.configure(session: nil, ambient: false)
    }
}

final class MovieCanvas: UIView {
    private weak var session: PlaybackSession?
    private let video = AVPlayerLayer()
    var onFirstFrame: (() -> Void)?
    private var firstFrameObservation: NSKeyValueObservation?
    // Fade the two bars together, independently of their frequent color changes.
    private let ambientLayer = CALayer()
    private var pendingAmbientFade: CFTimeInterval?
    // Each bar samples its own strip of the same tiny, diffused color map.
    private let nearEdge = CALayer()
    private let farEdge = CALayer()
    private let falloff = CAGradientLayer()
    private var ambient = false
    private var active = UIApplication.shared.applicationState == .active
    private var itemObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private weak var observedItem: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var timeObserver: Any?
    private var orientationTask: Task<Void, Never>?
    private var pausedSample: Task<Void, Never>?
    private var orientation = CGAffineTransform.identity
    private var renderTask: Task<Void, Never>?
    private var lastFrame: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        layer.addSublayer(ambientLayer)
        for edge in [nearEdge, farEdge] {
            edge.magnificationFilter = .linear
            ambientLayer.addSublayer(edge)
        }
        let outside = UIColor.black.withAlphaComponent(0.60).cgColor
        let inside = UIColor.black.withAlphaComponent(0.14).cgColor
        falloff.colors = [outside, inside, inside, outside]
        layer.addSublayer(falloff)
        firstFrameObservation = video.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.video.isReadyForDisplay, self.onFirstFrame != nil else { return }
                self.firstFrameObservation = nil
                self.onFirstFrame?()
                self.onFirstFrame = nil
            }
        }
        video.videoGravity = .resizeAspect
        layer.addSublayer(video)
        for notification in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                             UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(activityChanged(_:)),
                                                   name: notification, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    func configure(session: PlaybackSession?, ambient enabled: Bool) {
        self.session = session
        let player = session?.player
        if video.player !== player {
            stopSampling()
            itemObservation = nil
            video.player = player
            itemObservation = player?.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.syncItem() }
            }
            syncItem()
        }
        if enabled != ambient {
            ambient = enabled
            refreshVisibility()
        }
    }

    private func syncItem() {
        let item = video.player?.currentItem
        // Multiple queued KVO callbacks can already point at the same new item.
        if let item, observedItem === item { return }
        stopSampling()
        observedItem = item
        if item != nil, ambient, active {
            pendingAmbientFade = session?.opening.ambientFadeDuration
        }
        sizeObservation = item?.observe(\.presentationSize, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.setNeedsLayout() }
        }
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshVisibility()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = observedItem?.presentationSize ?? .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = size.width > 0 && size.height > 0 && !bounds.isEmpty
            ? AVMakeRect(aspectRatio: size, insideRect: bounds) : bounds
        layoutEdges(around: video.frame)
        CATransaction.commit()
        refreshVisibility()
    }

    private func layoutEdges(around picture: CGRect) {
        ambientLayer.frame = bounds
        let sides = bounds.width - picture.width > 1
        let length = sides ? bounds.width : bounds.height
        let space = sides ? bounds.width - picture.width : bounds.height - picture.height
        // Don't carry an unused entrance over to a later manual rotation.
        if space <= 1, !bounds.isEmpty, let size = observedItem?.presentationSize,
           size.width > 0, size.height > 0 {
            pendingAmbientFade = nil
        }
        let depth = max(0, space * 0.5)
        let fraction = min(0.5, depth / max(1, length))
        falloff.frame = bounds
        falloff.startPoint = .zero
        falloff.endPoint = sides ? CGPoint(x: 1, y: 0) : CGPoint(x: 0, y: 1)
        falloff.locations = [0, NSNumber(value: Double(fraction)), NSNumber(value: Double(1 - fraction)), 1]

        // Mirror only the outer bands. The first few percent often contain encoded
        // black pixels. Taking samples slightly inboard preserves the scene colors.
        for edge in [nearEdge, farEdge] {
            let first = edge === nearEdge
            let start: CGFloat = first ? 0.05 : 0.79
            if sides {
                edge.bounds = CGRect(x: 0, y: 0, width: depth, height: bounds.height)
                edge.position = CGPoint(x: first ? bounds.minX + depth / 2 : bounds.maxX - depth / 2,
                                        y: bounds.midY)
                edge.contentsRect = CGRect(x: start, y: 0, width: 0.16, height: 1)
                edge.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
            } else {
                edge.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: depth)
                edge.position = CGPoint(x: bounds.midX,
                                        y: first ? bounds.minY + depth / 2 : bounds.maxY - depth / 2)
                edge.contentsRect = CGRect(x: 0, y: start, width: 1, height: 0.16)
                edge.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
            }
        }
    }

    @objc private func activityChanged(_ notification: Notification) {
        active = notification.name == UIApplication.didBecomeActiveNotification
        if !active { pendingAmbientFade = nil }
        refreshVisibility()
    }

    private func refreshVisibility() {
        guard ambient, let player = video.player, let item = observedItem, item === player.currentItem else {
            stopSampling()
            return
        }
        // Keep the output attached to this item across app switches and transient
        // layout changes. Only the work that consumes frames follows visibility.
        let hasBars = bounds.width - video.frame.width > 1 || bounds.height - video.frame.height > 1
        guard active, window != nil, !bounds.isEmpty, hasBars else {
            suspendSampling()
            return
        }
        guard timeObserver == nil else { return }
        if output == nil { attachOutput(to: item) }
        // The media clock stops while paused, unlike a display link running at screen refresh rate.
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 6),
                                                       queue: .main) { [weak self] _ in
            Task { @MainActor in self?.requestSample() }
        }
        requestSample()
    }

    private func attachOutput(to item: AVPlayerItem) {
        let tap = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes())
        tap.suppressesPlayerRendering = false
        item.add(tap)
        output = tap
        orientationTask = Task { [weak self, weak tap] in
            let track = try? await item.asset.loadTracks(withMediaType: .video).first
            let transform = try? await track?.load(.preferredTransform)
            guard !Task.isCancelled, let self, let tap, self.output === tap else { return }
            self.orientation = transform ?? .identity
            self.orientationTask = nil
            self.requestSample()
        }
    }

    private func suspendSampling() {
        if let timeObserver { video.player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        pausedSample?.cancel()
        pausedSample = nil
        renderTask?.cancel()
        renderTask = nil
        lastFrame = 0
    }

    private func stopSampling() {
        suspendSampling()
        pendingAmbientFade = nil
        orientationTask?.cancel()
        orientationTask = nil
        if let output { observedItem?.remove(output) }
        output = nil
        orientation = .identity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ambientLayer.removeAnimation(forKey: "ambientEntrance")
        for edge in [nearEdge, farEdge] {
            edge.removeAllAnimations()
            edge.contents = nil
        }
        CATransaction.commit()
    }

    private func requestSample() {
        guard timeObserver != nil, orientationTask == nil else { return }
        // Coalesce time jumps while scrubbing. AVPlayerLayer still updates on every completed seek.
        pausedSample?.cancel()
        if video.player?.rate == 0 {
            pausedSample = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                self?.sample(paused: true)
            }
        } else {
            sample(paused: false)
        }
    }

    private func sample(paused: Bool) {
        guard timeObserver != nil, renderTask == nil, let tap = output, let item = observedItem,
              item === video.player?.currentItem, !bounds.isEmpty else { return }
        let now = CACurrentMediaTime()
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.45 : 0.14
        guard paused || now - lastFrame >= interval else { return }
        let time = item.currentTime()
        guard time.isNumeric else { return }
        let newFrame = tap.hasNewPixelBuffer(forItemTime: time)
            ? tap.pixelBufferAndDisplayTime(forItemTime: time).pixelBuffer : nil
        guard let pixels = newFrame ?? (paused ? video.displayedReadOnlyPixelBuffer() : nil) else { return }
        lastFrame = now
        let transform = orientation
        renderTask = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let image = AmbientImage.render(pixels, transform: transform)
            await self?.displayAmbientImage(image, interval: interval)
        }
    }

    private func displayAmbientImage(_ image: CGImage?, interval: CFTimeInterval) {
        // A cancelled render can finish after foregrounding with the very same output.
        guard !Task.isCancelled else { return }
        renderTask = nil
        guard let image, let item = observedItem, item === video.player?.currentItem else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Start on the first usable image. Later samples update color only.
        if let duration = pendingAmbientFade {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ambientLayer.add(fade, forKey: "ambientEntrance")
        }
        for edge in [nearEdge, farEdge] {
            if pendingAmbientFade == nil {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = max(0.18, interval)
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                edge.add(transition, forKey: "colorFade")
            }
            edge.contents = image
        }
        pendingAmbientFade = nil
        CATransaction.commit()
    }
}

private enum AmbientImage {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(_ pixels: CVReadOnlyPixelBuffer, transform t: CGAffineTransform) -> CGImage? {
        pixels.withUnsafeBuffer { buffer in
            // Core Image uses Y-up coordinates. Recenter the track after rotating or mirroring it.
            let frame = CIImage(cvPixelBuffer: buffer).transformed(by:
                CGAffineTransform(a: t.a, b: -t.b, c: -t.c, d: t.d, tx: 0, ty: 0))
            let source = frame.extent
            guard !source.isEmpty else { return nil }
            // Normalize by axis so the color regions stay distinct even for very
            // wide or tall videos. Blurring happens after scaling, independent of
            // the source resolution. A single texture survives screen rotation.
            let target = CGRect(x: 0, y: 0, width: 88, height: 88)
            let sx = target.width / source.width
            let sy = target.height / source.height
            let tiny = frame.transformed(by: CGAffineTransform(a: sx, b: 0, c: 0, d: sy,
                tx: -source.minX * sx, ty: -source.minY * sy))
            let light = tiny.clampedToExtent()
                .applyingGaussianBlur(sigma: 6.5)
                .cropped(to: target)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.55])
                .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.20])
            return context.createCGImage(light, from: target)
        }
    }
}
