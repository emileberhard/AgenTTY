import SwiftUI

@safe
struct GlassCapsuleBar<Content: View>: View {
    static var sharedCornerRadius: CGFloat { 20 }

    let fixedWidth: CGFloat
    let horizontalContentPadding: CGFloat
    let verticalContentPadding: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: fixedWidth, alignment: .leading)
            .padding(.horizontal, horizontalContentPadding)
            .padding(.vertical, verticalContentPadding)
        .containerShape(.rect(cornerRadius: Self.sharedCornerRadius))
        .glassEffect(AppTheme.glass(.regular), in: .rect(cornerRadius: Self.sharedCornerRadius))
        .overlay {
            ConcentricRectangle(
                corners: .concentric(minimum: .fixed(Self.sharedCornerRadius)),
                isUniform: true
            )
            .stroke(AppTheme.surfaceOrnamentStroke, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 7)
    }
}
