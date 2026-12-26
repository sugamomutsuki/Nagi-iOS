import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension SubtitleStyle.Ink {
    fileprivate var uiColor: UIColor {
        switch self {
        case .white: .white
        case .warm: UIColor(red: 1, green: 0.92, blue: 0.58, alpha: 1)
        case .blue: UIColor(red: 0.66, green: 0.89, blue: 1, alpha: 1)
        case .green: UIColor(red: 0.73, green: 1, blue: 0.78, alpha: 1)
        }
    }
}

struct SubtitleSnapshot: Equatable, Sendable {
    let text: String
    let style: SubtitleStyle

    /// Both the player and the optional PNG overlay use the same typography and video-relative size.
    func draw(in rect: CGRect, clearance: CGFloat = 0, minimum: CGFloat = 0) {
        let fontSize = max(minimum, min(rect.width * 0.048, rect.height * 0.047)) * CGFloat(style.size)
        guard fontSize > 0, let context = UIGraphicsGetCurrentContext() else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let string = NSAttributedString(string: String(text.prefix(2048)), attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: style.ink.uiColor, .strokeColor: UIColor.black,
            .strokeWidth: style.outline ? -3.5 : 0, .paragraphStyle: paragraph
        ])
        let width = rect.width * 0.90
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        let bounds = string.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                         options: options, context: nil)
        let height = min(ceil(bounds.height + fontSize * 0.08), rect.height * 0.65)
        let lift = max(rect.height * CGFloat(style.lift), clearance)
        let y = max(rect.minY, rect.maxY - lift - height)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: fontSize * 0.05),
                          blur: fontSize * 0.12, color: UIColor.black.cgColor)
        string.draw(with: CGRect(x: rect.midX - width / 2, y: y, width: width, height: height),
                    options: options, context: nil)
        context.restoreGState()
    }
}

private final class SubtitleCanvas: UIView {
    var frameText: SubtitleSnapshot?
    var ratio = CGSize.zero
    var clearance: CGFloat = 0

    override func draw(_ rect: CGRect) {
        guard let frameText, !bounds.isEmpty, ratio.width > 0, ratio.height > 0 else { return }
        let video = AVMakeRect(aspectRatio: ratio, insideRect: bounds)
        let inset = max(0, clearance - (bounds.maxY - video.maxY))
        frameText.draw(in: video, clearance: inset, minimum: 14)
    }
}

private struct SubtitleDrawing: UIViewRepresentable {
    let sample: SubtitleSnapshot?
    let ratio: CGSize
    let clearance: CGFloat
    func makeUIView(context: Context) -> SubtitleCanvas {
        let canvas = SubtitleCanvas()
        canvas.isOpaque = false
        canvas.isUserInteractionEnabled = false
        canvas.contentMode = .redraw
        return canvas
    }
    func updateUIView(_ canvas: SubtitleCanvas, context: Context) {
        guard canvas.frameText != sample || canvas.ratio != ratio || canvas.clearance != clearance else { return }
        canvas.frameText = sample
        canvas.ratio = ratio
        canvas.clearance = clearance
        canvas.setNeedsDisplay()
    }
}

struct SubtitleOverlay: View {
    @ObservedObject var controller: SubtitleController
    @ObservedObject var session: PlaybackSession
    let controlsVisible: Bool

    var body: some View {
        if controller.isEnabled {
            TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !session.playing || session.scrubbing)) { _ in
                let clock = session.player.currentTime().seconds
                let time = session.scrubbing || !clock.isFinite ? session.position : clock
                let ratio = CGSize(width: CGFloat(session.metadata.width), height: CGFloat(session.metadata.height))
                SubtitleDrawing(sample: controller.display(at: time), ratio: ratio,
                                clearance: controlsVisible ? (session.landscape ? 128 : 148) : 20)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Use whole percentages for detents so floating-point drift can't hide a default or endpoint.
private struct SubtitleTicks {
    enum Pulse { case selection, landmark }
    private var lastPulse = -TimeInterval.infinity
    private var lastLandmark = -TimeInterval.infinity

    mutating func move(from old: Int, to value: Int, range: ClosedRange<Int>, normal: Int,
                       interval: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Pulse? {
        guard old != value else { return nil }
        if value == normal || value == range.lowerBound || value == range.upperBound {
            // An ordinary tick just before the default mustn't suppress the stronger cue.
            guard now - lastLandmark >= 0.075 else { return nil }
            lastLandmark = now
            lastPulse = now
            return .landmark
        }
        guard (old - normal) / interval != (value - normal) / interval,
              now - lastPulse >= 0.075 else { return nil }
        lastPulse = now
        return .selection
    }
}

private struct SubtitleSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Int>
    let step: Int
    let interval: Int
    let normal: Int
    let haptics: PlaybackHaptics
    @State private var ticks = SubtitleTicks()

    private var percent: Binding<Double> {
        Binding(get: { (value * 100).rounded() }, set: { raw in
            let old = Int((value * 100).rounded())
            let next = min(range.upperBound, max(range.lowerBound, Int(raw.rounded())))
            guard old != next else { return }
            value = Double(next) / 100
            switch ticks.move(from: old, to: next, range: range, normal: normal, interval: interval) {
            case .selection: haptics.selection()
            case .landmark: haptics.landmark()
            case nil: break
            }
        })
    }

    var body: some View {
        Slider(value: percent, in: Double(range.lowerBound)...Double(range.upperBound), step: Double(step))
    }
}

private func delayTenths(_ seconds: Double) -> Int {
    Int((min(5, max(-5, seconds)) * 10).rounded())
}

struct SubtitlePanel: View {
    @ObservedObject var controller: SubtitleController
    let haptics: PlaybackHaptics
    let close: () -> Void
    @State private var page: Page = .tracks
    @State private var removing: SubtitleController.Track?
    @Environment(\.accessibilityReduceMotion) private var reduced

    private enum Page: String {
        case tracks = "字幕", secondary = "第二字幕", style = "字幕设置"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if page != .tracks {
                    Button { navigate(.tracks) } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(GlassPress())
                    .panelControl()
                    .accessibilityLabel("返回")
                }
                Text(page.rawValue).font(.headline)
                Spacer()
                if controller.loading { ProgressView().controlSize(.small) }
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .panelControl()
                .accessibilityLabel("关闭")
            }
            Divider()
            if page == .style {
                settings
            } else {
                choices.disabled(controller.loading)
            }
            if let error = controller.errorText {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(.vertical, 8)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16).padding(.vertical, 8)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(ProbeScreen.requests) { request in
            if case .subtitleSettings = request { navigate(.style) }
        }
        #endif
        .fileImporter(isPresented: $controller.isPickingFile, allowedContentTypes: [.data]) { result in
            do { controller.importFile(try result.get()) }
            catch { controller.errorText = error.localizedDescription }
        }
        .alert("移除字幕副本？", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { track in
            Button("移除", role: .destructive) { controller.removeImport(track) }
            Button("取消", role: .cancel) {}
        } message: { track in
            Text("仅移除 Nagi 中的「\(track.url?.lastPathComponent ?? track.title)」副本，原文件会保留。")
        }
    }

    private func navigate(_ to: Page) {
        withAnimation(reduced ? .linear(duration: 0.12) : .snappy(duration: 0.22)) { page = to }
    }

    @ViewBuilder private var choices: some View {
        let additional = page == .secondary
        let candidates = controller.tracks.filter { $0.url != nil && $0.id != controller.primary }
        row("关闭", selected: additional ? controller.secondary == nil : !controller.isEnabled) {
            if additional {
                controller.select(controller.primary)
                navigate(.tracks)
            } else { controller.select("") }
        }
        ForEach(additional ? candidates : controller.tracks) { track in
            row(track.title, detail: track.detail,
                selected: additional ? controller.secondary == track.id : controller.primary == track.id) {
                if additional {
                    controller.select(controller.primary, second: track.id)
                    navigate(.tracks)
                } else if controller.primary != track.id {
                    controller.select(track.id)
                }
            }
            .contextMenu {
                if track.isImported {
                    Button("移除字幕副本", systemImage: "trash", role: .destructive) { removing = track }
                }
            }
        }
        if !additional {
            Divider()
            row("从文件中选择", icon: "folder", detail: "SRT · VTT · ASS · SSA") { controller.isPickingFile = true }
            if controller.isEnabled && !candidates.isEmpty {
                let title = controller.tracks.first { $0.id == controller.secondary }?.title ?? "关闭"
                row("第二字幕", icon: "captions.bubble", detail: title, next: true) { navigate(.secondary) }
            }
            row("字幕设置", icon: "slider.horizontal.3", next: true) { navigate(.style) }
        }
    }

    private func row(_ title: String, icon: String? = nil, detail: String? = nil, selected: Bool = false,
                     next: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let icon { Image(systemName: icon).frame(width: 22) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(2)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").fontWeight(.semibold) }
                if next { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
            }
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelRowPress())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // Only control writes produce feedback. Loading a movie or resetting all controls
    // at once bypasses these bindings, even when the saved values change.
    private var delay: Binding<Int> {
        Binding(get: { delayTenths(controller.delay) }, set: { raw in
            let next = min(50, max(-50, raw))
            guard next != delayTenths(controller.delay) else { return }
            controller.delay = Double(next) / 10
            if next == 0 { haptics.landmark() } else { haptics.selection() }
        })
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("大小")
                SubtitleSlider(value: $controller.style.size, range: 70...160, step: 5, interval: 5,
                               normal: 100, haptics: haptics)
                Text("\(Int((controller.style.size * 100).rounded()))%").monospacedDigit()
            }
            .panelControl()
            HStack {
                Text("颜色")
                Spacer()
                ForEach(SubtitleStyle.Ink.allCases, id: \.self) { ink in
                    Button {
                        guard controller.style.ink != ink else { return }
                        controller.style.ink = ink
                        haptics.selection()
                    } label: {
                        Circle().fill(Color(uiColor: ink.uiColor)).frame(width: 24, height: 24)
                            .overlay {
                                if controller.style.ink == ink {
                                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.black)
                                }
                            }
                            .frame(width: 34, height: 38)
                    }
                    .buttonStyle(GlassPress())
                    .panelControl()
                    .accessibilityLabel(ink.rawValue)
                    .accessibilityAddTraits(controller.style.ink == ink ? .isSelected : [])
                }
            }
            Toggle("黑色描边", isOn: $controller.style.outline)
                .panelControl()
            HStack {
                Text("上下位置")
                SubtitleSlider(value: $controller.style.lift, range: 2...65, step: 1, interval: 3,
                               normal: 6, haptics: haptics)
            }
            .panelControl()
            Divider()
            Stepper(value: delay, in: -50...50) {
                Text(String(format: "延迟 %+.1f 秒", abs(controller.delay) < 0.05 ? 0 : controller.delay))
                    .monospacedDigit()
            }
            .accessibilityValue(String(format: "%+.1f 秒", Double(delay.wrappedValue) / 10))
            .panelControl()
            Text("负值提前显示，正值推迟显示。").font(.caption).foregroundStyle(.secondary)
            Toggle("截图包含字幕", isOn: $controller.style.includeInPNG)
                .panelControl()
            Button {
                controller.style = SubtitleStyle()
                controller.delay = 0
                haptics.success()
            } label: {
                Text("恢复默认设置").frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PanelRowPress())
        }
        .padding(.top, 10)
    }
}

#if DEBUG && targetEnvironment(simulator)
@MainActor
func checkSubtitleHaptics() -> Bool {
    var size = SubtitleTicks()
    var lift = SubtitleTicks()
    func font(_ from: Int, _ to: Int, _ time: TimeInterval) -> SubtitleTicks.Pulse? {
        size.move(from: from, to: to, range: 70...160, normal: 100, interval: 5, now: time)
    }
    func position(_ from: Int, _ to: Int, _ time: TimeInterval) -> SubtitleTicks.Pulse? {
        lift.move(from: from, to: to, range: 2...65, normal: 6, interval: 3, now: time)
    }
    return font(100, 105, 1) == .selection && font(105, 110, 1.02) == nil
        && font(110, 100, 1.04) == .landmark && font(100, 100, 1.2) == nil
        && font(100, 70, 1.5) == .landmark && font(70, 160, 2) == .landmark
        && position(6, 7, 1) == nil && position(7, 9, 1.1) == .selection
        && position(9, 6, 1.12) == .landmark && position(6, 2, 1.5) == .landmark
        && position(2, 65, 2) == .landmark && position(65, 65, 3) == nil
        && delayTenths(0.3 - 0.2 - 0.1) == 0 && delayTenths(-5.1) == -50 && delayTenths(5.1) == 50
}
#endif

// Keep the normal Settings layout intact. Unmatched copies are reachable even
// after their original movie has been replaced or removed from the library.
struct SubtitleCopyCleanup: ViewModifier {
    @EnvironmentObject private var library: VideoLibrary
    @State private var scan: UUID?
    @State private var copies: [SubtitleFiles.Copy] = []
    @State private var inspecting = false
    @State private var reviewing = false
    @State private var selection: SubtitleFiles.Copy?
    @State private var message: String?

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .contextMenu {
                Button("管理未匹配的字幕副本", systemImage: "captions.bubble") {
                    inspecting = true
                }
                .disabled(inspecting)
            }
            .task(id: inspecting) {
                guard inspecting else { return }
                defer { inspecting = false }
                // A folder may have gone offline since the last foreground scan.
                await library.waitForRefresh()
                guard !Task.isCancelled else { return }
                guard let current = library.completedScan, let movies = library.subtitleInventory() else {
                    message = "请确认所有挂载文件夹均可访问，刷新影片库后再试。"
                    return
                }
                do {
                    let result = try await SubtitleFiles.unmatched(for: movies)
                    guard !Task.isCancelled else { return }
                    guard current == library.completedScan else {
                        message = "影片库已更新，请重新检查。"
                        return
                    }
                    scan = current
                    copies = result
                    reviewing = true
                } catch {
                    if !Task.isCancelled { message = "暂时无法读取字幕副本，请稍后重试。" }
                }
            }
            .confirmationDialog(copies.isEmpty ? "没有未匹配的字幕副本" : "选择要移除的字幕副本",
                                isPresented: $reviewing, titleVisibility: .visible) {
                ForEach(copies) { copy in
                    Button(label(copy)) { selection = copy }
                }
                Button("取消", role: .cancel) {}
            } message: {
                if !copies.isEmpty { Text("这些副本与当前影片库不匹配，可能属于已替换、移走或取消挂载的影片。") }
            }
            .alert("移除字幕副本？", isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }
            ), presenting: selection) { copy in
                Button("移除", role: .destructive) {
                    guard let scan, scan == library.completedScan else {
                        message = "影片库已更新，请重新检查。"
                        return
                    }
                    do {
                        try SubtitleFiles.removeImport(copy.url, key: copy.key, matching: copy)
                        copies.removeAll { $0 == copy }
                    } catch {
                        message = "未能移除，请重新检查字幕副本。"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { copy in
                Text("仅移除 Nagi 内的副本，保留原文件。\n\(label(copy))")
            }
            .alert("字幕副本", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) {
                Button("好") { message = nil }
            } message: { Text(message ?? "") }
    }

    private func label(_ copy: SubtitleFiles.Copy) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(copy.size), countStyle: .file)
        return "\(copy.url.lastPathComponent) · \(size) · \(copy.date.formatted())"
    }
}
