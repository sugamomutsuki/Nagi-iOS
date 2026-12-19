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

struct SubtitlePanel: View {
    @ObservedObject var controller: SubtitleController
    let close: () -> Void
    @State private var page: Page = .tracks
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
        .fileImporter(isPresented: $controller.isPickingFile, allowedContentTypes: [.data]) { result in
            do { controller.importFile(try result.get()) }
            catch { controller.errorText = error.localizedDescription }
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

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("大小")
                Slider(value: $controller.style.size, in: 0.7...1.6, step: 0.05)
                Text("\(Int((controller.style.size * 100).rounded()))%").monospacedDigit()
            }
            .panelControl()
            HStack {
                Text("颜色")
                Spacer()
                ForEach(SubtitleStyle.Ink.allCases, id: \.self) { ink in
                    Button { controller.style.ink = ink } label: {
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
                }
            }
            Toggle("黑色描边", isOn: $controller.style.outline)
                .panelControl()
            HStack {
                Text("上下位置")
                Slider(value: $controller.style.lift, in: 0.02...0.65, step: 0.01)
            }
            .panelControl()
            Divider()
            Stepper(value: $controller.delay, in: -5...5, step: 0.1) {
                Text(String(format: "延迟 %+.1f 秒", abs(controller.delay) < 0.05 ? 0 : controller.delay))
                    .monospacedDigit()
            }
            .panelControl()
            Text("负值提前显示，正值推迟显示。").font(.caption).foregroundStyle(.secondary)
            Toggle("截图包含字幕", isOn: $controller.style.includeInPNG)
                .panelControl()
            Button {
                controller.style = SubtitleStyle()
                controller.delay = 0
            } label: {
                Text("恢复默认设置").frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PanelRowPress())
        }
        .padding(.top, 10)
    }
}
