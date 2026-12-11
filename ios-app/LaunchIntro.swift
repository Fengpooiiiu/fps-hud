import SwiftUI

/// 图标上那条曲线，用同一个路径比例画出来。
struct FrameCurve: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var p = Path()
        // 和 App 图标同一条线：左下起，两个峰，收在右上。
        p.move(to: CGPoint(x: w * 0.12, y: h * 0.80))
        p.addCurve(to: CGPoint(x: w * 0.46, y: h * 0.28),
                   control1: CGPoint(x: w * 0.26, y: h * 0.80),
                   control2: CGPoint(x: w * 0.30, y: h * 0.28))
        p.addCurve(to: CGPoint(x: w * 0.72, y: h * 0.68),
                   control1: CGPoint(x: w * 0.58, y: h * 0.28),
                   control2: CGPoint(x: w * 0.62, y: h * 0.68))
        p.addCurve(to: CGPoint(x: w * 0.88, y: h * 0.34),
                   control1: CGPoint(x: w * 0.80, y: h * 0.68),
                   control2: CGPoint(x: w * 0.82, y: h * 0.34))
        return p
    }
}

/// 启动动画：黑底上，曲线从左往右画出来，落一个点，名字再淡入。
struct LaunchIntro: View {
    @State private var draw: CGFloat = 0
    @State private var dotIn = false
    @State private var titleIn = false

    var body: some View {
        GeometryReader { geo in
            let width = min(max(geo.size.width * 0.58, 260), 460)
            let lineWidth = max(width * 0.016, 4)

            ZStack {
                Color(red: 0.027, green: 0.027, blue: 0.039)
                    .ignoresSafeArea()

                VStack(spacing: 30) {
                    ZStack {
                        FrameCurve()
                            .trim(from: 0, to: draw)
                            .stroke(Theme.accent,
                                    style: StrokeStyle(lineWidth: lineWidth,
                                                       lineCap: .round,
                                                       lineJoin: .round))
                            .frame(width: width, height: width * 0.62)
                            .shadow(color: Theme.accent.opacity(0.55), radius: lineWidth * 1.6)

                        Circle()
                            .fill(Theme.accent)
                            .frame(width: lineWidth * 2.1, height: lineWidth * 2.1)
                            .offset(x: width * 0.38, y: -width * 0.62 * 0.16)
                            .opacity(dotIn ? 1 : 0)
                    }
                    .frame(height: width * 0.62)

                    Text("FishHUD")
                        .font(.system(size: max(width * 0.085, 22), weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .opacity(titleIn ? 1 : 0)
                        .offset(y: titleIn ? 0 : 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.75)) { draw = 1 }
            withAnimation(.easeOut(duration: 0.25).delay(0.72)) { dotIn = true }
            withAnimation(.easeOut(duration: 0.4).delay(0.5)) { titleIn = true }
        }
    }
}
