import SwiftUI

/// 整页那层极淡的网格，底部再往上渐亮一层光。
/// 液态玻璃要靠它折出明暗——纯黑底上什么都不折，玻璃只会是一块灰。
struct MetricGrid: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let lineColor: Color = scheme == .dark
            ? Color.white.opacity(0.070)
            : Color.black.opacity(0.060)
        let glowColor: Color = scheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.025)

        Canvas { ctx, size in
            let step: CGFloat = 44
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            ctx.stroke(path, with: .color(lineColor), lineWidth: 0.5)
        }
        .background(
            LinearGradient(colors: [.clear, glowColor],
                           startPoint: .center,
                           endPoint: .bottom)
        )
        .blendMode(scheme == .dark ? .plusLighter : .normal)
        .allowsHitTesting(false)
    }
}
