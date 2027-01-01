import SwiftUI
import AVFoundation

private enum OverlayPage { case playlist, speed, options, info }

struct PlayerScreen: View {
    @ObservedObject var session: PlaybackSession
    private let onClose: () -> Void
    @State private var presented = false
    @State private var closing = false
    @State private var hasFrame = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage(NagiKeys.ambient) private var ambient = true
    @AppStorage(NagiKeys.brightnessGesture) private var brightnessGesture = true
    @StateObject private var brightness = PlaybackBrightness()
    @AppStorage(NagiKeys.mode) private var mode: EndMode = .stop
    @AppStorage(NagiKeys.controlHideDelay) private var controlHideDelay: ControlHideDelay = .defaultValue
    @State private var controls = true
    @State private var popup: OverlayPage?
    @State private var measuredHeight: CGFloat?
    @ScaledMetric(relativeTo: .subheadline) private var playlistRowHeight: CGFloat = 56
    @State private var interaction = 0
    @State private var haptics = PlaybackHaptics()
    @State private var swipe: SeekOrigin?
    @State private var jump: PlaybackFeedback?

    init(session: PlaybackSession, onClose: @escaping () -> Void) {
        self.onClose = onClose
        self.session = session
    }

    private var chrome: Bool {
        presented && !closing && controls && popup == nil && !session.holding && !session.scrubbing && jump == nil
    }
    // Playback ticks must not restart the timer. A change in eligibility,
    // the selected delay or a fresh control interaction cancels the old task.
    private struct HideRequest: Equatable {
        let duration: Duration
        let interaction: Int
    }

    private var hideRequest: HideRequest? {
        // Once the first frame has appeared, advancing the queue must not
        // reset a running timeout, even when each clip is shorter than it.
        guard chrome, !brightness.isAdjusting, phase == .active, session.playing,
              session.ready || hasFrame, !voiceOver,
              let duration = controlHideDelay.duration else { return nil }
        return HideRequest(duration: duration, interaction: interaction)
    }

    private var motion: Animation {
        reduced ? .linear(duration: 0.12) : .easeInOut(duration: 0.22)
    }
    private var panelMotion: Animation {
        reduced ? .linear(duration: 0.14) : .snappy(duration: 0.28, extraBounce: 0.035)
    }

    var body: some View {
        PlayerViewport(session: session, presented: $presented, closing: closing, onClose: onClose) { size, insets in
            content(size, insets: insets)
        }
        .allowsHitTesting(presented && !closing)
        .accessibilityHidden(!presented || closing)
        .environment(\.colorScheme, .dark)
        .onAppear {
            session.start(waitForPresentation: true)
            session.updateScenePhase(phase)
        }
        .onChange(of: presented) { _, visible in
            if visible {
                session.didPresent()
                showControls()
            }
        }
        .task(id: hideRequest) { [request = hideRequest] in
            guard let request else { return }
            do { try await Task.sleep(for: request.duration) } catch { return }
            guard !Task.isCancelled, request == hideRequest else { return }
            controls = false
        }
        .onDisappear {
            brightness.restore()
            session.stop()
        }
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(ProbeScreen.requests) { request in
            switch request {
            case .playlist: openMenu(.playlist)
            case .speed: openMenu(.speed)
            case .options: openMenu(.options)
            case .close: closeMenu()
            case .exitPlayer: dismiss()
            case .readControls(let reply): reply(controls)
            case .tapMovie: tapMovie()
            default: break
            }
        }
        #endif
        .onChange(of: phase) { _, now in
            if now != .active {
                swipe = nil
                brightness.cancel()
            }
            if now == .background { brightness.restore() }
            session.updateScenePhase(now)
            if now == .active && !session.playing { controls = true }
        }
        .onChange(of: session.errorText) { _, error in
            if error != nil { popup = nil; showControls() }
        }
        .onChange(of: session.playing) { _, now in
            if !now && phase == .active && jump == nil { controls = true }
        }
        .onChange(of: session.ready) { _, ready in
            // Presentation and user actions own visibility across item changes.
            swipe = nil
            jump = nil
            brightness.cancel()
            // Keep the playlist open if a short movie ends while browsing.
            if !ready, popup != .playlist { popup = nil }
        }
        .onChange(of: brightnessGesture) { _, enabled in
            if !enabled { brightness.restore() }
        }
        .onChange(of: session.scrubbing) { _, active in
            if !active { swipe = nil }
        }
        .onChange(of: voiceOver) { _, enabled in if enabled { showControls() } }
        .accessibilityAction(.escape) {
            if popup != nil { closeMenu() } else { dismiss() }
        }
    }

    private func dismiss() {
        guard !closing else { return }
        closing = true
        brightness.restore()
        session.pause() // Keep the last decoded frame attached until the return completes.
    }

    private func content(_ size: CGSize, insets: UIEdgeInsets) -> some View {
        let wide = size.width > size.height
        let side: CGFloat = wide ? max(46, size.width * 0.064, insets.left, insets.right) : 15
        let top: CGFloat = wide ? max(24, insets.top) : max(52, insets.top) + 4
        let bottom: CGFloat = wide ? max(24, insets.bottom) : max(35, insets.bottom + 6)
        let showBar = chrome || session.scrubbing
        let canAdjustBrightness = brightnessGesture && session.ready && phase == .active
            && !session.scrubbing && !session.holding && !closing && popup == nil
        // Keep the controls in place while judging the video's actual brightness.
        let dimControls = chrome && !brightness.isAdjusting
        let dimming: Double = popup == nil ? (dimControls ? 0.19 : 0) : (popup == .info ? 0.19 : 0.22)
        return ZStack {
            PlaybackSurface(session: session, ambient: ambient, hasFrame: $hasFrame)
                .allowsHitTesting(false)
            if let poster = session.openingPoster, (!hasFrame || !presented), session.errorText == nil, !closing {
                Image(uiImage: poster)
                    .resizable().scaledToFit()
                    .allowsHitTesting(false)
                    .transition(.opacity.animation(.easeOut(duration: 0.16)))
            }
            Color.black.opacity(dimming)
                .animation(motion, value: dimming)
                .allowsHitTesting(false)
            PlaybackGestures(singleTap: tapMovie, doubleTap: doubleTap, drag: { dx, done in
                pan(dx, width: size.width, ended: done)
            }, hold: changeHold, brightness: canAdjustBrightness ? brightness : nil)
            .allowsHitTesting(popup == nil)
            .accessibilityHidden(true)

            if let error = session.errorText {
                VStack(spacing: 12) {
                    Image(systemName: "film").font(.largeTitle)
                    Text("无法播放").font(.headline)
                    Text(error).font(.callout).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340).padding(.horizontal, 30)
            } else if !session.ready {
                if presented && !closing && session.opening.showsLoadingIndicator {
                    ProgressView().controlSize(.large)
                }
            } else {
                transport(size: size).revealed(chrome, reduce: reduced)
            }
            VStack(spacing: 0) {
                topRow.revealed(chrome, reduce: reduced)
                Spacer(minLength: 0)
                if session.ready {
                    actionRow.revealed(chrome, reduce: reduced)
                        .padding(.bottom, wide ? 12 : 13)
                    TimelineBar(session: session, haptics: haptics, onInteraction: showControls)
                        .revealed(showBar, reduce: reduced)
                        .allowsHitTesting(swipe == nil)
                }
            }
            .padding(.horizontal, side)
            .padding(.top, top)
            .padding(.bottom, bottom)
            if let swipe {
                let delta = Int((session.position - swipe.start).rounded())
                Text((delta >= 0 ? "+" : "−") + String(abs(delta)) + " 秒")
                    .font(.headline.monospacedDigit())
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .allowsHitTesting(false)
            }
            if let jump {
                feedback(jump, side: side, bottom: bottom)
            }
            statusBanner(top: top, wide: wide)
            menus(size, side: side, bottom: bottom, wide: wide)
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }

    private func feedback(_ jump: PlaybackFeedback, side: CGFloat, bottom: CGFloat) -> some View {
        SeekFeedback(event: jump, playing: session.playing,
                     progress: session.position / max(0.001, session.duration), side: side, bottom: bottom)
            .task(id: jump.latest.id) {
                do { try await Task.sleep(for: .seconds(jump.lifetime)) } catch { return }
                guard self.jump?.latest.id == jump.latest.id else { return }
                self.jump = nil
            }
    }

    private func statusBanner(top: CGFloat, wide: Bool) -> some View {
        VStack {
            if session.holding {
                Label(rateText(session.speed), systemImage: "forward.fill")
                    .font(.subheadline.bold()).padding(.horizontal, 19).padding(.vertical, 11)
                    .glassEffect(.regular, in: .capsule)
            } else if brightness.percent != nil || session.message != nil {
                Group {
                    if let percent = brightness.percent {
                        HStack(spacing: 7) {
                            Image(systemName: "sun.max.fill")
                            Text("100%").hidden().overlay { Text("\(percent)%") }
                        }
                        .monospacedDigit()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("亮度 \(percent)%")
                    } else if let message = session.message {
                        Text(message).multilineTextAlignment(.center)
                    }
                }
                .font(.callout)
                .padding(.vertical, 10).padding(.horizontal, 16)
                .glassEffect(.regular, in: .capsule)
                .frame(maxWidth: wide ? 320 : 280)
                .padding(.top, wide ? 0 : 55)
                .transition(.opacity)
            }
            Spacer()
        }
        .padding(.top, top + 3)
        .animation(motion, value: session.holding)
        .animation(motion, value: brightness.percent != nil)
        .allowsHitTesting(false)
    }

    private func changeHold(_ entering: Bool) {
        guard session.hold(entering) else { return }
        if entering { jump = nil }
        if phase == .active { haptics.temporaryRate(entering: entering) }
    }

    private func doubleTap(_ direction: Int) -> Bool {
        guard session.ready, !session.scrubbing, !session.holding else { return false }
        if direction == 0 {
            let wasPlaying = session.playing
            session.toggle()
            guard session.playing != wasPlaying else { return false }
            jump = PlaybackFeedback(direction: 0)
            haptics.playbackToggle()
        } else {
            let before = session.position
            session.skip(Double(direction) * 10)
            let moved = abs(session.position - before)
            guard moved > 0 else { return false }
            jump = PlaybackFeedback(direction: direction, distance: moved, after: jump)
            haptics.skip(toEdge: session.position <= 0 || session.position >= session.duration)
        }
        if controlHideDelay != .never { controls = false }
        return true
    }

    private func pan(_ dx: CGFloat, width: CGFloat, ended: Bool) {
        guard session.ready, session.duration > 0, !session.holding else { return }
        if swipe == nil {
            guard !ended, !session.scrubbing else { return }
            let initial = SeekOrigin(start: session.position, duration: session.duration, width: width, onTimeline: false)
            guard initial.target(dx) != initial.start else { return }
            swipe = initial
            jump = nil
            haptics.begin()
        }
        guard let initial = swipe else { return }
        let target = initial.target(dx)
        haptics.update(target, from: initial, ended: ended)
        if ended { swipe = nil }
        session.scrub(to: target / initial.duration, ended: ended)
    }

    private var topRow: some View {
        HStack {
            roundButton(.init(symbol: "xmark", diameter: 44, fontSize: 19), "关闭播放器") { dismiss() }
            Spacer()
            Button {
                session.snapshot(haptics: haptics)
                showControls()
            } label: {
                Group {
                    if session.saving { ProgressView() } else { Image(systemName: "camera") }
                }
                .font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(GlassPress())
            .accessibilityLabel("截图保存到相册")
            .disabled(session.saving || !session.ready)
        }
    }

    private func transport(size: CGSize) -> some View {
        let wide = size.width > size.height
        let spacing = wide ? min(105, max(24, size.width * 0.153 - 78)) : max(10, min(32, (size.width - 252) / 4))
        let showingFeedback = jump?.direction == 0
        return HStack(spacing: spacing) {
            roundButton(.init(symbol: "gobackward.10", diameter: 64, fontSize: 30), "后退 10 秒") { session.skip(-10) }
            roundButton(.playPause(showPlay: !session.playing), session.playing ? "暂停" : "播放") { session.toggle() }
                // Preserve the HStack geometry while the two side buttons fade.
                // Block the parent's fade for this icon so opposite glyphs never overlap.
                .opacity(showingFeedback ? 0 : 1)
                .transaction { transaction in
                    if showingFeedback {
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                }
            roundButton(.init(symbol: "goforward.10", diameter: 64, fontSize: 30), "前进 10 秒") { session.skip(10) }
        }
    }

    private func roundButton(_ icon: PlayerControlIcon, _ label: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            showControls()
        } label: {
            icon
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(GlassPress())
        .accessibilityLabel(label)
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            Button { openMenu(.playlist) } label: {
                Image(systemName: "list.bullet")
                    .frame(width: 52, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("播放列表")
            Button { openMenu(.speed) } label: {
                Text(rateText(session.rate)).monospacedDigit()
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 58, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("播放速度 " + rateText(session.rate))
            Button { session.rotate(); showControls() } label: {
                Image(systemName: "rotate.right")
                    .frame(width: 52, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(session.landscape ? "切换竖屏" : "切换横屏")
            Button { openMenu(.options) } label: {
                Image(systemName: "ellipsis")
                    .fontWeight(.bold)
                    .frame(width: 48, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("更多设置")
        }
        .buttonStyle(GlassPress(round: false))
        .font(.system(size: 19, weight: .medium))
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func menus(_ size: CGSize, side: CGFloat, bottom: CGFloat, wide: Bool) -> some View {
        let clearance = bottom + 44 + (wide ? 12 : 13)
        let available = max(145, size.height - clearance - (wide ? 14 : 62))
        return ZStack(alignment: .bottomTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { closeMenu() }
                .accessibilityHidden(true)
            if let page = popup, page != .info {
                let width = min(page == .playlist ? 332 : 270, size.width - 2 * side)
                // Align each transition with the actual button centre in the action capsule.
                let fromRight: CGFloat = page == .playlist ? 188 : (page == .speed ? 133 : 28)
                let height = min(available, measuredHeight ?? initialHeight(page))
                let anchor = UnitPoint(x: max(0, (width - fromRight) / (width + side)),
                                       y: (height - 22) / (height + clearance))
                menuContent(page)
                    .frame(width: width, height: height)
                    .pressablePanel(cornerRadius: 28)
                    .padding(.trailing, side)
                    .padding(.bottom, clearance)
                    .transition(reduced ? .opacity : .scale(scale: 0.16, anchor: anchor).combined(with: .opacity))
                    .zIndex(1)
            }
            if popup == .info {
                MovieInfoPanel(metadata: session.metadata, close: closeMenu, dimming: 0.04)
                    .zIndex(2)
            }
        }
        .allowsHitTesting(popup != nil)
        .accessibilityHidden(popup == nil)
    }

    @ViewBuilder private func menuContent(_ page: OverlayPage) -> some View {
        if page == .playlist {
            // Only visible rows participate in layout, even in very large folders.
            playlistPanel
        } else {
            ScrollView {
                Group {
                    switch page {
                    case .speed: speedPanel
                    case .options: optionsPanel
                    case .playlist, .info: EmptyView()
                    }
                }
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { value in
                    guard popup == page, value > 0, measuredHeight != value else { return }
                    withAnimation(measuredHeight == nil || reduced ? nil : .snappy(duration: 0.23)) {
                        measuredHeight = value
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(page)
        }
    }

    private func initialHeight(_ page: OverlayPage) -> CGFloat {
        switch page {
        case .playlist: return 61 + max(44, playlistRowHeight) * CGFloat(min(8, session.queue.count))
        case .speed: return 224
        case .options: return 154 + 44 * CGFloat(EndMode.allCases.count)
        case .info: return 0
        }
    }

    private var playlistPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("播放列表").font(.headline)
                Spacer()
                Button(action: closeMenu) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .panelControl()
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 16)
            Divider().padding(.horizontal, 16)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(session.queue) { movie in
                            playlistRow(movie)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: session.movie.id, initial: true) { _, id in
                    withAnimation(nil) { reader.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(.vertical, 8)
    }

    private func playlistRow(_ movie: Movie) -> some View {
        let current = movie.id == session.movie.id
        return Button {
            if session.selectMovie(id: movie.id) { haptics.selection() }
            closeMenu()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark").fontWeight(.semibold)
                    .opacity(current ? 1 : 0).accessibilityHidden(true)
                Text(movie.url.lastPathComponent)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.subheadline)
            .padding(.vertical, 6)
            .frame(minHeight: max(44, playlistRowHeight))
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelRowPress())
        .accessibilityLabel(movie.url.lastPathComponent)
        .accessibilityAddTraits(current ? .isSelected : [])
        .disabled(!session.ready)
    }

    private var speedPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("播放速度").font(.headline)
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach([[0.5, 0.75, 1.0], [1.25, 1.5, 1.75], [2.0, 2.5, 3.0]], id: \.self) { group in
                    GridRow {
                        ForEach(group, id: \.self) { speed in
                            Button {
                                if session.rate != speed {
                                    session.setRate(speed)
                                    haptics.selection()
                                }
                                closeMenu()
                            } label: {
                                Text(rateText(speed)).font(.subheadline.weight(.medium))
                                    .frame(width: 72, height: 44)
                                    .background(.white.opacity(speed == session.rate ? 0.26 : 0.08), in: Capsule())
                            }
                            .buttonStyle(GlassPress(round: false))
                            .panelControl()
                            .accessibilityAddTraits(speed == session.rate ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
    }

    private var optionsPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("播放模式").font(.footnote).foregroundStyle(.secondary)
                .padding(.vertical, 8)
            ForEach(EndMode.allCases, id: \.self) { choice in
                Button {
                    haptics.choice($mode).wrappedValue = choice
                    closeMenu()
                } label: {
                    HStack {
                        Label(choice.title, systemImage: choice.icon)
                        Spacer()
                        if mode == choice { Image(systemName: "checkmark").fontWeight(.semibold) }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(PanelRowPress())
                .accessibilityAddTraits(mode == choice ? .isSelected : [])
            }
            Divider()
            Toggle(isOn: $ambient) { Label("氛围模式", systemImage: "light.max") }
                .frame(minHeight: 52)
                .panelControl()
            Divider()
            Button { openMenu(.info) } label: {
                HStack {
                    Label("影片信息", systemImage: "info.circle")
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.frame(minHeight: 45).contentShape(Rectangle())
            }
            .buttonStyle(PanelRowPress())
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func openMenu(_ page: OverlayPage) {
        measuredHeight = nil
        withAnimation(panelMotion) { popup = page }
    }

    private func closeMenu() {
        withAnimation(panelMotion) { popup = nil }
        showControls()
    }

    private func tapMovie() {
        guard session.errorText == nil else { return }
        jump = nil
        controls.toggle()
    }

    private func showControls() {
        controls = true
        interaction &+= 1
    }
}

private extension View {
    // Keep controls mounted so a tap can reverse an in-flight transition without a flash.
    func revealed(_ visible: Bool, reduce: Bool) -> some View {
        self.opacity(visible ? 1 : 0)
            .scaleEffect(visible || reduce ? 1 : 0.965)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .animation(.easeInOut(duration: reduce ? 0.12 : 0.23), value: visible)
    }
}
