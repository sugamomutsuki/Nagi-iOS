import SwiftUI

extension View {
    func pressablePanel(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .clipShape(shape)
            .contentShape(.interaction, shape)
            .glassEffect(.regular.interactive(), in: shape)
    }
}

struct PanelRowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.16 : 0))
                    .padding(.horizontal, -7)
            }
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
