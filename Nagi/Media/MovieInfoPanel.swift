import SwiftUI

/// Uses the player's coordinate space, even when iPhone portrait lock is on.
struct MovieInfoPanel: View {
    let metadata: MovieMetadata?
    let close: () -> Void
    var dimming: Double = 0.16

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var regularRow: CGFloat = 43
    @State private var atTop = true
    @State private var canDismissDrag: Bool?
    @GestureState private var dragging = false
    @State private var travel: CGFloat = 0
    @State private var closing = false
    @State private var presented = false

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let wide = size.width > size.height
            let side: CGFloat = wide ? min(60, size.width * 0.058) : 12
            let bottom: CGFloat = wide ? 16 : max(18, proxy.safeAreaInsets.bottom)
            let available: CGFloat = max(1, size.height - bottom - (wide ? 16 : 52))
            let preferredWidth: CGFloat = typeSize.isAccessibilitySize ? 475 : 318
            let landscapeWidth: CGFloat = max(preferredWidth, min(440, size.width * 0.36))
            let width: CGFloat = min(max(1, size.width - side * 2), wide ? landscapeWidth : 510)
            let rows = (metadata ?? MovieMetadata()).rows
            let count = CGFloat(max(1, rows.count))
            let rowHeight: CGFloat = wide ? max(31, min(regularRow, (available - 76) / count)) : regularRow
            let height: CGFloat = min(available, count * rowHeight + (wide ? 76 : 92))

            let distance = wide ? width + side : height + bottom
            let fraction = min(1, travel / max(1, distance))
            let offset = presented ? travel : (reduceMotion ? 0 : distance)

            // Animate opacity on a stationary screen-sized layer. Only the glass moves.
            ZStack(alignment: wide ? .trailing : .bottom) {
                Color.black.opacity(presented ? dimming * Double(1 - fraction) : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }
                    .accessibilityHidden(true)

                details(rows, rowHeight: rowHeight, compact: wide)
                    .frame(width: width, height: height, alignment: .top)
                    .pressablePanel(cornerRadius: 32)
                    .contentShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                    .simultaneousGesture(swipeToClose(wide: wide))
                    .padding(.horizontal, side)
                    .padding(.bottom, wide ? 0 : bottom)
                    .offset(x: wide ? offset : 0, y: wide ? 0 : offset)
                    .opacity(presented ? 1 : 0)
                    .accessibilityAction(.escape) { dismiss() }
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "movieDetails")
            .onChange(of: dragging) { _, active in
                // Includes interruptions where the gesture never receives onEnded.
                if !active { resetDrag() }
            }
            .onChange(of: wide) { _, _ in resetDrag() }
            .onAppear {
                withAnimation(reduceMotion ? .easeIn(duration: 0.12) : .smooth(duration: 0.28)) {
                    presented = true
                }
            }
        }
        .accessibilityAddTraits(.isModal)
        .transition(.identity)
    }

    private func details(_ rows: [(label: String, value: String)],
                         rowHeight: CGFloat, compact: Bool) -> some View {
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("影片信息")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 35, height: 35)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .panelControl()
                .accessibilityLabel("关闭影片信息")
            }
            .padding(.leading, 22)
            .padding(.trailing, 12)
            .padding(.top, compact ? 10 : 16)
            .padding(.bottom, compact ? 4 : 10)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows.indices, id: \.self) { index in
                        let row = rows[index]
                        HStack(spacing: 12) {
                            Text(row.label)
                                .foregroundStyle(.secondary)
                                .layoutPriority(1)
                            Spacer(minLength: 0)
                            Text(row.value)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .redacted(reason: metadata == nil ? .placeholder : [])
                                .multilineTextAlignment(.trailing)
                        }
                        .font(compact ? .callout : .body)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: rowHeight)
                        .overlay(alignment: .bottom) {
                            if index < rows.count - 1 {
                                Divider()
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, 22)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 1
            } action: { _, value in
                atTop = value
            }
            .padding(.bottom, compact ? 16 : 20)
        }
        .foregroundStyle(.primary)
    }

    private func swipeToClose(wide: Bool) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("movieDetails"))
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { gesture in
                guard presented, !closing else { return }
                let delta = gesture.translation
                let amount = wide ? delta.width : delta.height
                let cross = wide ? delta.height : delta.width
                if canDismissDrag == nil {
                    canDismissDrag = (wide || atTop) && amount > abs(cross)
                }
                if canDismissDrag == true { travel = max(0, amount) }
            }
            .onEnded { gesture in
                let predicted = gesture.predictedEndTranslation
                let projected = wide ? predicted.width : predicted.height
                if canDismissDrag == true, travel > 64 || (travel > 20 && projected > 130) {
                    dismiss()
                } else {
                    resetDrag()
                }
            }
    }

    private func resetDrag() {
        guard !closing else { return }
        canDismissDrag = nil
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.23)) { travel = 0 }
    }

    private func dismiss() {
        guard !closing else { return }
        closing = true
        withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.22)) {
            presented = false
        } completion: {
            close()
        }
    }
}
