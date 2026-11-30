import SwiftUI

enum ToolCardStyle {
    static let panelWidth: CGFloat = 286
    static let inset: CGFloat = 16
    static let spacing: CGFloat = 12
    static let title = Font.system(size: 14, weight: .semibold)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11)
    static let faceValue = Font.system(size: 12, weight: .semibold).monospacedDigit()
    static let faceCaption = Font.system(size: 10)
    static let compactValue = Font.system(size: 10, weight: .semibold).monospacedDigit()
    static let symbolSize: CGFloat = 16
    static let compactSymbolSize: CGFloat = 13
    static let value = Font.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit()
}

struct ToolCardPanel<Content: View>: View {
    let width: CGFloat
    let spacing: CGFloat
    @ViewBuilder var content: () -> Content

    init(width: CGFloat = ToolCardStyle.panelWidth, spacing: CGFloat = ToolCardStyle.spacing,
         @ViewBuilder content: @escaping () -> Content) {
        self.width = width
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .font(ToolCardStyle.body)
            .padding(ToolCardStyle.inset)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ToolCardHeading<Accessory: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    @ViewBuilder var accessory: () -> Accessory

    init(_ title: String, symbol: String, tint: Color, @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.accessory = accessory
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(ToolCardStyle.title)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            accessory()
        }
    }
}

extension ToolCardHeading where Accessory == EmptyView {
    init(_ title: String, symbol: String, tint: Color) {
        self.init(title, symbol: symbol, tint: tint) { EmptyView() }
    }
}

struct ToolCardMeter: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.10))
                Capsule().fill(tint)
                    .frame(width: geometry.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

extension View {
    func toolShelfTileSurface(radius: CGFloat) -> some View {
        modifier(ToolShelfTileSurface(radius: radius))
    }
}

private struct ToolShelfTileSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(Color(nsColor: .controlBackgroundColor).opacity(reduceTransparency ? 1 : 0.68)))
            .overlay(shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.32 : 0.08), lineWidth: 0.5)
                .allowsHitTesting(false).accessibilityHidden(true))
    }
}
