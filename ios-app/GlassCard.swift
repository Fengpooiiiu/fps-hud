import SwiftUI

/// 卡片统一走液态玻璃：iOS 26 用系统的 glassEffect，老系统退回毛玻璃。
struct GlassCard: ViewModifier {
    var radius: CGFloat = 20
    var tint: Color = .clear

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if tint == .clear {
                content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            } else {
                content.glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            }
        } else {
            content
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}

/// 把相邻的玻璃放进同一个容器，系统和成一整块，边缘才不会各自发白。
struct GlassRoot: ViewModifier {
    var spacing: CGFloat = 16

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

extension View {
    func glassCard(radius: CGFloat = 20, tint: Color = .clear) -> some View {
        modifier(GlassCard(radius: radius, tint: tint))
    }

    func glassRoot(spacing: CGFloat = 16) -> some View {
        modifier(GlassRoot(spacing: spacing))
    }
}

/// 触觉反馈。点按钮、配对成功时给一下，手感会实在很多。
enum Haptics {
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
