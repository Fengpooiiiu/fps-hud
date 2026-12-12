import Foundation
import AppIntents

/// 快捷指令 / Siri 用的一条：把「打开 FishHUD 并带面板启动游戏」做成一键。
///
/// 真正启动要配对记录、VPN、App 状态都在，这些只有 App 进程里才可靠，
/// 所以这个意图只做一件事：写一个待启动标记然后把 App 拉起来，
/// 启动由 `ContentView` 在前台接手。这样不会在后台跑出半个会话。
struct LaunchGameIntent: AppIntent {
    static var title: LocalizedStringResource = "启动游戏"
    static var description = IntentDescription("打开 FishHUD 并带 Metal 面板启动游戏")
    /// 需要界面：配对、VPN、启动都依赖 App 在前台。
    static var openAppWhenRun: Bool = true

    @Parameter(title: "游戏名称", description: "留空就用上次选中的游戏")
    var gameName: String?

    static var parameterSummary: some ParameterSummary {
        Summary("启动 \(\.$gameName)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        var payload: [String: Any] = ["at": Date().timeIntervalSince1970]
        if let gameName, !gameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["name"] = gameName
        }
        UserDefaults.standard.set(payload, forKey: Self.pendingKey)
        return .result(dialog: "打开 FishHUD，正在准备面板")
    }

    /// ContentView 认这个键。
    static let pendingKey = "pendingLaunchRequest"
}

/// 主屏小组件用的那条，不带参数，名字直接叫「一键启动」。
struct QuickLaunchIntent: AppIntent {
    static var title: LocalizedStringResource = "一键启动游戏"
    static var description = IntentDescription("用上次选好的游戏，带 Metal 面板一键启动")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(["at": Date().timeIntervalSince1970], forKey: LaunchGameIntent.pendingKey)
        return .result()
    }
}

/// 让这两条出现在「快捷指令」的 FishHUD 分类里。
struct FishHUDShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickLaunchIntent(),
            phrases: [
                "用 \(.applicationName) 启动游戏",
                "让 \(.applicationName) 带面板启动"
            ],
            shortTitle: "一键启动",
            systemImageName: "play.fill"
        )
    }
}
