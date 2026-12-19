import AVFoundation
import CoreImage
import CoreVideo
import MediaPlayer
import SwiftUI
import UIKit

/// The foreground always uses the original AVPlayerLayer, including during seeks.
struct PlaybackSurface: UIViewRepresentable {
    let player: AVPlayer
    let ambient: Bool

    func makeUIView(context: Context) -> MovieCanvas {
        let canvas = MovieCanvas(frame: .zero)
        canvas.configure(player: player, ambient: ambient)
        return canvas
    }

    func updateUIView(_ canvas: MovieCanvas, context: Context) {
        canvas.configure(player: player, ambient: ambient)
    }

    static func dismantleUIView(_ canvas: MovieCanvas, coordinator: ()) {
        canvas.configure(player: nil, ambient: false)
    }
}

final class MovieCanvas: UIView {
    private let video = AVPlayerLayer()
    private let glow = CALayer()
    private var ambient = false
    private var itemObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private weak var observedItem: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var timeObserver: Any?
    private var orientationTask: Task<Void, Never>?
    private var pausedSample: Task<Void, Never>?
    private var orientation = CGAffineTransform.identity
    private var rendering = false
    private var lastFrame: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        glow.opacity = 0.62
        glow.magnificationFilter = .linear
        layer.addSublayer(glow)
        video.videoGravity = .resizeAspect
        layer.addSublayer(video)
        for notification in [UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(activityChanged(_:)),
                                                   name: notification, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    func configure(player: AVPlayer?, ambient enabled: Bool) {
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
        stopSampling()
        let item = video.player?.currentItem
        observedItem = item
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
        glow.frame = bounds
        video.frame = size.width > 0 && size.height > 0 && !bounds.isEmpty
            ? AVMakeRect(aspectRatio: size, insideRect: bounds) : bounds
        CATransaction.commit()
        refreshVisibility()
    }

    @objc private func activityChanged(_ notification: Notification) {
        refreshVisibility()
    }

    private func refreshVisibility() {
        let hasBars = bounds.width - video.frame.width > 1 || bounds.height - video.frame.height > 1
        guard ambient, hasBars, window != nil, UIApplication.shared.applicationState == .active,
              let player = video.player, let item = observedItem, item === player.currentItem else {
            stopSampling()
            return
        }
        guard output == nil else { return }
        let tap = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        tap.suppressesPlayerRendering = false
        item.add(tap)
        output = tap
        orientationTask = Task { [weak self, weak tap] in
            let track = try? await item.asset.loadTracks(withMediaType: .video).first
            let transform = try? await track?.load(.preferredTransform)
            guard !Task.isCancelled, let self, let tap, self.output === tap else { return }
            self.orientation = transform ?? .identity
            self.requestSample()
        }
        // The media clock stops while paused, unlike a display link running at screen refresh rate.
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 6),
                                                       queue: .main) { [weak self] _ in
            Task { @MainActor in self?.requestSample() }
        }
    }

    private func stopSampling() {
        if let timeObserver { video.player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        orientationTask?.cancel()
        orientationTask = nil
        pausedSample?.cancel()
        pausedSample = nil
        if let output { observedItem?.remove(output) }
        output = nil
        rendering = false
        orientation = .identity
        lastFrame = 0
        glow.removeAllAnimations()
        glow.contents = nil
    }

    private func requestSample() {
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
        guard !rendering, let tap = output, let item = observedItem,
              item === video.player?.currentItem, !bounds.isEmpty else { return }
        let now = CACurrentMediaTime()
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.45 : 0.14
        guard paused || now - lastFrame >= interval else { return }
        let time = item.currentTime()
        guard time.isNumeric else { return }
        let newFrame = tap.hasNewPixelBuffer(forItemTime: time)
            ? tap.pixelBufferAndDisplayTime(forItemTime: time).pixelBuffer : nil
        guard let pixels = newFrame ?? (paused ? video.displayedReadOnlyPixelBuffer() : nil) else { return }
        rendering = true
        lastFrame = now
        let size = bounds.size
        let transform = orientation
        Task { [weak self, weak tap] in
            let image = await Task.detached(priority: .utility) {
                AmbientImage.render(pixels, size: size, transform: transform)
            }.value
            guard let self, let tap, self.output === tap else { return }
            self.rendering = false
            guard let image else { return }
            let transition = CATransition()
            transition.type = .fade
            transition.duration = interval
            self.glow.add(transition, forKey: "colorFade")
            self.glow.contents = image
        }
    }
}

private enum AmbientImage {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(_ pixels: CVReadOnlyPixelBuffer, size: CGSize, transform t: CGAffineTransform) -> CGImage? {
        pixels.withUnsafeBuffer { buffer in
            // Core Image uses Y-up coordinates. Recenter the track after rotating or mirroring it.
            let frame = CIImage(cvPixelBuffer: buffer).transformed(by:
                CGAffineTransform(a: t.a, b: -t.b, c: -t.c, d: t.d, tx: 0, ty: 0))
            let source = frame.extent
            guard !source.isEmpty else { return nil }
            let scale = 112 / max(size.width, size.height)
            let target = CGRect(x: 0, y: 0, width: round(size.width * scale), height: round(size.height * scale))
            let fit = min(target.width / source.width, target.height / source.height)
            let tiny = frame.transformed(by: CGAffineTransform(a: fit, b: 0, c: 0, d: fit,
                tx: target.midX - source.midX * fit, ty: target.midY - source.midY * fit))
            // Extend the nearest edge colors into the bars, then diffuse them on a tiny canvas.
            let light = tiny.clampedToExtent()
                .applyingGaussianBlur(sigma: 8)
                .cropped(to: target)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.22])
            return context.createCGImage(light, from: target)
        }
    }
}

/// MPVolumeView keeps the hardware buttons, audio route and software slider in sync.
struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        view.backgroundColor = .clear
        view.tintColor = .white
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setMinimumVolumeSliderImage(track(.white), for: .normal)
        view.setMaximumVolumeSliderImage(track(UIColor.white.withAlphaComponent(0.32)), for: .normal)
        view.setVolumeThumbImage(UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }, for: .normal)
        return view
    }

    private func track(_ color: UIColor) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: 9, height: 7)
        return UIGraphicsImageRenderer(size: rect.size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 3.5).fill()
        }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 4), resizingMode: .stretch)
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {}
}
