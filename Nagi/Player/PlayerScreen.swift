import SwiftUI
import AVFoundation

private enum OverlayPage { case speed, options, info }

struct PlayerScreen: View {
    @ObservedObject var session: PlaybackSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage(NagiKeys.ambient) private var ambient = true
    @AppStorage(NagiKeys.mode) private var mode: EndMode = .stop
    @State private var controls = true
    @State private var popup: OverlayPage?
    @State private var hideTask: Task<Void, Never>?
    @GestureState private var touchingVolume = false
    @GestureState private var holding = false
    @State private var flipped = false

    private var wide: Bool { session.landscape }
    private var visible: Bool { controls && popup == nil && !session.holding }
    private var chrome: Bool { visible && !session.scrubbing }

    var body: some View {
        GeometryReader { geometry in
            let screen = geometry.size
            let size = wide ? CGSize(width: screen.height, height: screen.width) : screen
            content(size)
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(wide ? (flipped ? -90 : 90) : 0))
                .position(x: screen.width * 0.5, y: screen.height * 0.5)
                .animation(reduceMotion ? nil : .snappy(duration: 0.32), value: wide)
        }
        .ignoresSafeArea()
        .background(.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .environment(\.colorScheme, .dark)
        .onAppear {
            flipped = UIDevice.current.orientation == .landscapeRight
            session.start()
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            session.stop()
        }
        .onChange(of: holding) { _, now in session.hold(now) }
        .onChange(of: phase) { _, now in
            if now == .inactive { session.finishScrubIfNeeded() }
            if now == .background { session.background() }
            if now == .active { session.foreground() }
        }
        .onChange(of: session.errorText) { _, message in
            if message != nil { popup = nil; showControls() }
        }
        .onChange(of: session.playing) { _, now in
            if !now { controls = true }
            scheduleHide()
        }
        .onChange(of: session.ready) { _, _ in showControls() }
        .onChange(of: session.scrubbing) { _, _ in showControls() }
        .onChange(of: session.holding) { _, _ in scheduleHide() }
        .onChange(of: popup) { _, _ in scheduleHide() }
        .onChange(of: touchingVolume) { _, _ in scheduleHide() }
        .accessibilityAction(.escape) {
            if popup != nil { popup = nil } else { dismiss() }
        }
    }

    private func content(_ size: CGSize) -> some View {
        let side: CGFloat = wide ? max(46, size.width * 0.064) : 15
        let top: CGFloat = wide ? 15 : max(52, UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }.max() ?? 55) + 4
        return ZStack {
            PlaybackSurface(player: session.player, ambient: ambient)
                .allowsHitTesting(false)
            Color.black.opacity(chrome ? 0.19 : 0)
                .contentShape(Rectangle())
                .onTapGesture {
                    if session.errorText == nil {
                        controls.toggle()
                        scheduleHide()
                    }
                }
                .simultaneousGesture(pressGesture)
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
                ProgressView().controlSize(.large)
            } else if chrome {
                transport(size: size)
            }
            VStack(spacing: 0) {
                if chrome {
                    topRow
                }
                Spacer(minLength: 0)
                if visible && session.ready {
                    if !session.scrubbing {
                        actionRow.padding(.bottom, wide ? 10 : 13)
                    }
                    TimelineBar(session: session)
                }
            }
            .padding(.horizontal, side)
            .padding(.top, top)
            .padding(.bottom, wide ? 17 : 35)
            if popup == .info {
                MovieInfoPanel(metadata: session.metadata) { popup = nil }
            } else if let popup {
                menu(page: popup, size: size, side: side)
            }
            if session.holding || session.message != nil {
                VStack {
                    if session.holding {
                        Label(rateText(session.speed), systemImage: "forward.fill")
                            .font(.subheadline.bold()).padding(.horizontal, 19).padding(.vertical, 11)
                            .glassEffect(.regular, in: .capsule)
                    } else if let message = session.message {
                        Text(message).font(.callout).multilineTextAlignment(.center)
                            .padding(.vertical, 10).padding(.horizontal, 16)
                            .glassEffect(.regular, in: .capsule)
                            .frame(maxWidth: wide ? 320 : 280)
                            .padding(.top, wide ? 0 : 55)
                    }
                    Spacer()
                }
                .padding(.top, top + 3)
                .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.18), value: chrome)
        .animation(.easeInOut(duration: 0.16), value: popup)
        .animation(.easeInOut(duration: 0.14), value: session.holding)
    }

    private var pressGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.34, maximumDistance: 28)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($holding) { value, state, _ in
                if case .second(true, _) = value { state = true }
            }
    }

    private var topRow: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 42, height: 42)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("关闭播放器")
            Spacer()
            HStack(spacing: 8) {
                SystemVolumeSlider().frame(width: wide ? 133 : 105, height: 36)
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 16))
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .glassEffect(.regular, in: .capsule)
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .updating($touchingVolume) { _, flag, _ in flag = true })
        }
    }

    private func transport(size: CGSize) -> some View {
        let gap = wide ? min(105, max(40, size.width * 0.15 - 70)) : max(14, size.width * 0.085)
        return HStack(spacing: gap) {
            roundButton("gobackward.10", "后退 10 秒", large: false) { session.skip(-10) }
            roundButton(session.playing ? "pause.fill" : "play.fill", session.playing ? "暂停" : "播放", large: true) {
                session.toggle()
            }
            roundButton("goforward.10", "前进 10 秒", large: false) { session.skip(10) }
        }
        .offset(y: wide ? -8 : 0)
    }

    private func roundButton(_ symbol: String, _ label: String, large: Bool, action: @escaping () -> Void) -> some View {
        let diameter: CGFloat = large ? (wide ? 82 : 76) : (wide ? 58 : 54)
        return Button {
            action()
            showControls()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: large ? 34 : 25, weight: large ? .bold : .medium))
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel(label)
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            Button { session.snapshot(); showControls() } label: {
                Group {
                    if session.saving { ProgressView() } else { Image(systemName: "camera") }
                }
                .frame(width: 52, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("截图保存到相册")
            .disabled(session.saving)
            Button { popup = .speed } label: {
                Text(rateText(session.rate)).monospacedDigit()
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 58, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("播放速度 " + rateText(session.rate))
            Button {
                if !wide { flipped = UIDevice.current.orientation == .landscapeRight }
                session.rotate()
                showControls()
            } label: {
                Image(systemName: "rotate.right")
                    .frame(width: 52, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(wide ? "切换竖屏" : "切换横屏")
            Button { popup = .options } label: {
                Image(systemName: "ellipsis")
                    .fontWeight(.bold)
                    .frame(width: 48, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("更多设置")
        }
        .font(.system(size: 19, weight: .medium))
        .padding(.horizontal, 4)
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func menu(page: OverlayPage, size: CGSize, side: CGFloat) -> some View {
        let available = max(170, size.height - (wide ? 45 : 155))
        return ZStack(alignment: .bottomTrailing) {
            Color.black.opacity(0.16).contentShape(Rectangle()).onTapGesture { popup = nil }
            Group {
                if page == .speed {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("播放速度").font(.headline)
                        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach([[0.5, 0.75, 1.0], [1.25, 1.5, 1.75], [2.0, 2.5, 3.0]], id: \.self) { group in
                                GridRow {
                                    ForEach(group, id: \.self) { speed in
                                        Button {
                                            session.setRate(speed)
                                            popup = nil
                                        } label: {
                                            Text(rateText(speed)).font(.subheadline.weight(.medium))
                                                .frame(width: 72, height: 44)
                                                .background(.white.opacity(speed == session.rate ? 0.26 : 0.08), in: Capsule())
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(18)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("播放模式").font(.footnote).foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                            ForEach(EndMode.allCases, id: \.self) { choice in
                                Button {
                                    mode = choice
                                    popup = nil
                                } label: {
                                    HStack {
                                        Label(choice.title, systemImage: choice.icon)
                                        Spacer()
                                        if mode == choice { Image(systemName: "checkmark").fontWeight(.semibold) }
                                    }.frame(minHeight: 44).contentShape(Rectangle())
                                }
                            }
                            Divider()
                            Toggle(isOn: $ambient) {
                                Label("氛围模式", systemImage: "light.max")
                            }.frame(minHeight: 52)
                            Divider()
                            Button { popup = .info } label: {
                                HStack {
                                    Label("影片信息", systemImage: "info.circle")
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                                }.frame(minHeight: 45).contentShape(Rectangle())
                            }
                        }.padding(.horizontal, 18).padding(.vertical, 10)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: min(270, size.width - side * 2), height: min(291, available))
                }
            }
            .glassEffect(.regular.tint(.black.opacity(0.24)), in: .rect(cornerRadius: 28))
            .padding(.trailing, side)
            .padding(.bottom, wide ? 22 : 38)
            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomTrailing)))
        }
    }

    private func showControls() {
        controls = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard controls, session.playing, session.ready, !session.scrubbing, !session.holding,
              popup == nil, !touchingVolume, !voiceOver else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3.2))
            if !Task.isCancelled { controls = false }
        }
    }
}

private struct TimelineBar: View {
    @ObservedObject var session: PlaybackSession
    @AppStorage(NagiKeys.remaining) private var remaining = true
    @GestureState private var dragging = false

    var body: some View {
        HStack(spacing: 9) {
            Text(clock(session.position)).layoutPriority(1)
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let fraction = min(1, max(0, session.position / max(session.duration, 0.001)))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.32))
                    Capsule().fill(.white).frame(width: width * CGFloat(fraction))
                }
                .frame(height: session.scrubbing ? 11 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($dragging) { _, flag, _ in flag = true }
                    .onChanged { session.scrub(to: Double($0.location.x / width), ended: false) }
                    .onEnded { session.scrub(to: Double($0.location.x / width), ended: true) })
            }
            .frame(height: 44)
            .onChange(of: dragging) { _, active in
                // System gestures may cancel a drag without dispatching onEnded.
                if !active { session.finishScrubIfNeeded() }
            }
            .accessibilityElement()
            .accessibilityLabel("播放进度")
            .accessibilityValue(clock(session.position))
            .accessibilityAdjustableAction { direction in
                session.skip(direction == .increment ? 10 : -10)
            }
            Button { remaining.toggle() } label: {
                Text(remaining ? "−" + clock(session.duration - session.position) : clock(session.duration))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            .accessibilityHint("切换剩余时间和总时长")
        }
        .font(.system(size: 14, weight: .medium).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 15)
        .glassEffect(.regular, in: .capsule)
    }

    private func clock(_ time: Double) -> String {
        let value = Int(max(0, time.isFinite ? time : 0))
        let tail = String(format: "%02d:%02d", (value / 60) % 60, value % 60)
        return session.duration < 3600 ? tail : "\(value / 3600):" + tail
    }
}
