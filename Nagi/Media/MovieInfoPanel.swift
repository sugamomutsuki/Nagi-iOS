import SwiftUI

/// Uses the player's coordinate space, even when iPhone portrait lock is on.
struct MovieInfoPanel: View {
    let metadata: MovieMetadata
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var regularRow: CGFloat = 43
    @State private var atTop = true
    @State private var startedAtTop: Bool? = nil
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
            let count = CGFloat(max(1, metadata.rows.count))
            let rowHeight: CGFloat = wide ? max(31, min(regularRow, (available - 76) / count)) : regularRow
            let height: CGFloat = min(available, count * rowHeight + (wide ? 76 : 92))

            ZStack(alignment: wide ? .trailing : .bottom) {
                Color.black.opacity(presented ? 0.16 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }
                    .accessibilityHidden(true)

                details(rowHeight: rowHeight, compact: wide)
                    .frame(width: width, height: height, alignment: .top)
                    .glassEffect(.regular.tint(.black.opacity(0.24)),
                                 in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                    .environment(\.colorScheme, .dark)
                    .simultaneousGesture(swipeToClose(wide: wide))
                    .padding(.horizontal, side)
                    .padding(.bottom, wide ? 0 : bottom)
                    .offset(x: wide && !presented && !reduceMotion ? 48 : 0,
                            y: !wide && !presented && !reduceMotion ? 48 : 0)
                    .opacity(presented ? 1 : 0)
                    .accessibilityAction(.escape) { dismiss() }
            }
            .frame(width: size.width, height: size.height)
            .onAppear {
                withAnimation(reduceMotion ? .easeIn(duration: 0.12) : .snappy(duration: 0.26)) {
                    presented = true
                }
            }
        }
        .transition(.opacity)
    }

    private func details(rowHeight: CGFloat, compact: Bool) -> some View {
        let rows = metadata.rows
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
                        .background(.white.opacity(0.14), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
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
                                .foregroundStyle(.white.opacity(0.78))
                                .layoutPriority(1)
                            Spacer(minLength: 0)
                            Text(row.value)
                                .fontWeight(.medium)
                                .monospacedDigit()
                                .multilineTextAlignment(.trailing)
                        }
                        .font(compact ? .callout : .body)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: rowHeight)
                        .overlay(alignment: .bottom) {
                            if index < rows.count - 1 {
                                Rectangle().fill(.white.opacity(0.17)).frame(height: 0.5)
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
        .foregroundStyle(.white)
    }

    private func swipeToClose(wide: Bool) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { _ in
                if startedAtTop == nil { startedAtTop = atTop }
            }
            .onEnded { gesture in
                defer { startedAtTop = nil }
                let offset = gesture.translation
                if wide {
                    if offset.width > max(56, abs(offset.height)) { dismiss() }
                } else if startedAtTop == true && offset.height > max(64, abs(offset.width)) {
                    dismiss()
                }
            }
    }

    private func dismiss() {
        withAnimation(.easeOut(duration: 0.16)) { close() }
    }
}
