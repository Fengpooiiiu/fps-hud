import SwiftUI
import UIKit

/// 一页：连上 → 配对 → 启动。只留启动要用的东西，外加一块设备铭牌。
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var pairing = PairingController.shared
    @ObservedObject private var probe = TunnelProbe.shared
    @Environment(\.scenePhase) private var scenePhase

    /// 记住上次带的游戏。
    @AppStorage("targetBundleId") private var targetBundleId: String = ""
    @AppStorage("targetName") private var targetName: String = ""
    /// 夜间（黑底）默认；打开就是白天浅底。
    @AppStorage("dayMode") private var dayMode: Bool = false

    @State private var showAppList = false
    @State private var showGuide = false
    @State private var showDiagnostics = false
    @State private var showThermal = false
    @State private var showIntro = true
    @State private var copiedTunnelDiag = false
    @State private var showTunnelModeDialog = false
    @State private var shareFile: SharedFile?
    /// 隧道卡片（失败卡 / WireGuard 引导卡）被用户点 ✕ 收起来了没有；记住。
    @AppStorage("tunnelCardDismissed") private var tunnelCardDismissed = false
    /// 启动进度：连隧道 0.35 → 注入 0.55 → 爬升到 0.75 → 成功满格。
    @State private var progress: Double = 0

    /// 和平精英。名字也能认出来，这个 id 只是第一步的捷径。
    private let pubgBundle = "com.tencent.tmgp.pubgmhd"

    // MARK: - 目标应用

    private var target: InstalledApp? {
        if !targetBundleId.isEmpty,
           let hit = model.apps.first(where: { $0.bundleId == targetBundleId }) {
            return hit
        }
        if let hit = model.apps.first(where: { $0.bundleId == pubgBundle }) {
            return hit
        }
        return model.apps.first {
            $0.name.contains("和平精英") || $0.name.lowercased().contains("pubg")
        }
    }

    private var targetTitle: String {
        if let t = target { return t.name }
        return targetName.isEmpty ? "选一个游戏" : targetName
    }

    private var isLaunching: Bool {
        if case .working = model.phase { return true }
        return false
    }

    private var failureText: String? {
        if case let .failed(message) = model.phase { return message }
        return nil
    }

    // MARK: - 主体

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            MetricGrid().ignoresSafeArea()

            page.glassRoot()

            if showIntro {
                LaunchIntro()
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .preferredColorScheme(dayMode ? .light : .dark)
        .task {
            model.bootstrap()
            if model.isPaired { await model.refreshApps() }
            await probe.autoStart()
            await handlePendingLaunchIfNeeded()
            // 动画大约一秒，留一点余量再淡出到主界面。
            try? await Task.sleep(nanoseconds: 1_450_000_000)
            withAnimation(.easeOut(duration: 0.45)) { showIntro = false }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                model.refreshVPN()
                Task { await probe.autoStart() }
            }
        }
        .onChange(of: model.isPaired) { paired in
            if paired { Haptics.success() }
        }
        .sheet(isPresented: $showAppList) { appListSheet }
        .sheet(isPresented: $showGuide) { guideSheet }
        .sheet(isPresented: $showDiagnostics) {
            OverallDiagnosticsView().environmentObject(model)
        }
        .sheet(isPresented: $showThermal) {
            ThermalSheet(dayMode: dayMode)
        }
        .sheet(item: $shareFile) { file in
            ActivityView(items: [file.url])
        }
        .confirmationDialog("隧道方式", isPresented: $showTunnelModeDialog, titleVisibility: .visible) {
            Button("重试连接") {
                tunnelCardDismissed = false
                Task { await probe.autoStart() }
            }
            ForEach(TunnelProbe.TunnelMode.allCases, id: \.rawValue) { option in
                Button(option == probe.mode ? "\(option.title)（当前）" : option.title) {
                    selectTunnelMode(option)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("有 VPN 权限的包走内置隧道；没有权限（免费证书签的）走 WireGuard。")
        }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 14) {
                header
                statusRow
                launchCard
                LaunchHistoryCard()
                plaque
                footer
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - 头

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("FishHUD")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("带 Metal 面板启动游戏")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)

            Button {
                Haptics.light()
                withAnimation(.easeInOut(duration: 0.25)) { dayMode.toggle() }
            } label: {
                Image(systemName: dayMode ? "moon.stars.fill" : "sun.max.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(dayMode ? .primary : Theme.accent)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            .glassCard(radius: 19)

            Button {
                Haptics.light()
                showDiagnostics = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            .glassCard(radius: 19)

            Button {
                Haptics.light()
                showGuide = true
            } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            .glassCard(radius: 19)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 两个状态

    private var statusRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    Haptics.light()
                    tunnelCardDismissed = false
                    showTunnelModeDialog = true
                    Task { await probe.autoStart() }
                } label: {
                    statusChip(
                        title: probe.isRunning ? "隧道已连" : (probe.failure != nil ? "隧道失败" : "隧道未连"),
                        detail: tunnelStatusDetail,
                        good: probe.isRunning
                    )
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    if !model.isPaired && !pairing.running { model.startPairing() }
                } label: {
                    statusChip(
                        title: model.isPaired ? "已配对" : (pairing.running ? "配对中" : "未配对"),
                        detail: model.isPaired
                            ? "配对记录已保存"
                            : (pairing.running ? "PIN \(pairing.pin ?? "…")" : "点这里开始配对"),
                        good: model.isPaired
                    )
                }
                .buttonStyle(.plain)
            }

            if !tunnelCardDismissed {
                if probe.phase == .needsWireGuard {
                    wireGuardGuideCard
                } else if let failure = probe.failure, !probe.isRunning {
                    tunnelFailureCard(failure)
                }
            }
        }
    }

    private var tunnelStatusDetail: String {
        if probe.isRunning { return probe.address ?? "10.7.1.1" }
        if probe.phase == .preparing { return "正在连接" }
        if probe.phase == .needsWireGuard { return "用 WireGuard 连" }
        if let failure = probe.failure { return failure.title }
        return "点这里连上隧道"
    }

    private func selectTunnelMode(_ mode: TunnelProbe.TunnelMode) {
        guard mode != probe.mode else { return }
        Haptics.light()
        probe.mode = mode
        tunnelCardDismissed = false
        Task { await probe.autoStart() }
    }

    private func copyTunnelDiagnostics() {
        Haptics.light()
        UIPasteboard.general.string = probe.diagnosticsText
        copiedTunnelDiag = true
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            copiedTunnelDiag = false
        }
    }

    private func closeTunnelCardButton() -> some View {
        Button {
            Haptics.light()
            tunnelCardDismissed = true
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 隧道失败时把原因摆出来，别让人只看到「未连」。
    private func tunnelFailureCard(_ failure: TunnelProbe.Failure) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.warn)
                Text(failure.title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                closeTunnelCardButton()
            }
            Text(failure.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Button {
                    copyTunnelDiagnostics()
                } label: {
                    smallButton(copiedTunnelDiag ? "已复制" : "复制诊断",
                                systemImage: copiedTunnelDiag ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    Task { await probe.autoStart() }
                } label: {
                    smallButton("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 16)
    }

    /// 没有 VPN 权限（免费证书签的包）：引导走 WireGuard，功能跟内置隧道一样。
    private var wireGuardGuideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.warn)
                Text("这个包没有 VPN 权限")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                closeTunnelCardButton()
            }
            Text("用免费证书签的包没有 VPN 隧道权限，内置隧道用不了。装 WireGuard，走同一条本地回环隧道，功能一样。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            guideStep(1, "装 WireGuard（美区 App Store，推荐）", actionTitle: "安装") {
                openWireGuardStore()
            }
            Text("国区搜不到 WireGuard 的话，可以先试 AmneziaWG。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 32)

            guideStep(2, "把配置导入 WireGuard", actionTitle: "导出配置") {
                exportWireGuardConfig()
            }
            guideStep(3, "在 WireGuard 里打开连接", actionTitle: nil, action: nil)

            Text("连上后切回 FishHUD 会自动检查；没变就点一下上面的隧道状态灯重试；还不行就把 FishHUD 从后台划掉重新打开。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    copyTunnelDiagnostics()
                } label: {
                    smallButton(copiedTunnelDiag ? "已复制" : "复制诊断",
                                systemImage: copiedTunnelDiag ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    Task { await probe.autoStart() }
                } label: {
                    smallButton("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18)
    }

    @ViewBuilder
    private func guideStep(_ index: Int, _ text: String, actionTitle: String?, action: (() -> Void)?) -> some View {
        HStack(spacing: 10) {
            Text("\(index)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accent.opacity(0.88)))
                .foregroundStyle(.white)
            Text(text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassCard(radius: 11)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func openWireGuardStore() {
        Haptics.light()
        if let url = URL(string: "https://apps.apple.com/app/wireguard/id1441195209") {
            UIApplication.shared.open(url)
        }
    }

    private func exportWireGuardConfig() {
        Haptics.light()
        let text = Bridge.loopbackConfig
        guard !text.isEmpty else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FishHUD.conf")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            shareFile = SharedFile(url: url)
        } catch {
            LogCenter.shared.append("[app] write FishHUD.conf failed: \(error.localizedDescription)")
        }
    }

    private func statusChip(title: String, detail: String, good: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle()
                    .fill(good ? Theme.good : Theme.warn)
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            Text(detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassCard(radius: 16)
    }

    // MARK: - 启动

    private var launchCard: some View {
        VStack(spacing: 12) {
            Button(action: onLaunch) {
                VStack(spacing: 6) {
                    if isLaunching {
                        Text(launchPhaseText)
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                    } else if failureText != nil {
                        Text("重试")
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                        Text(failureText ?? "")
                            .font(.system(size: 11))
                            .opacity(0.82)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    } else {
                        Text(target == nil ? "先选一个游戏" : "启动 \(targetTitle)")
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                        Text(target == nil
                             ? "选好之后，一键带面板进游戏"
                             : "带 Metal 面板启动，游戏自己会跳出来")
                            .font(.system(size: 11.5))
                            .opacity(0.82)
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 17)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(target == nil && !isLaunching ? Color.gray.opacity(0.45) : Theme.accent)
                )
            }
            .buttonStyle(PressScaleStyle())
            .disabled(isLaunching)

            if isLaunching || progress > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.10))
                        Capsule()
                            .fill(Theme.accent)
                            .frame(width: max(6, geo.size.width * min(max(progress, 0), 1)))
                    }
                }
                .frame(height: 6)
                .animation(.easeInOut(duration: 0.25), value: progress)
            }

            HStack(spacing: 8) {
                Button {
                    Haptics.light()
                    showAppList = true
                } label: {
                    smallButton("换一个游戏", systemImage: "square.grid.2x2")
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    Task { await model.refreshApps() }
                } label: {
                    smallButton("刷新列表", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    showDiagnostics = true
                } label: {
                    smallButton("诊断", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    showThermal = true
                } label: {
                    smallButton("温控", systemImage: "thermometer.sun.fill")
                }
                .buttonStyle(.plain)
            }

            if let seconds = model.lastLaunchSeconds {
                Text(String(format: "上次启动 %.1fs", seconds))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let message = model.lastMessage, !message.isEmpty, !isLaunching, failureText == nil {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
            }
        }
        .padding(14)
        .glassCard(radius: 20)
    }

    private var launchPhaseText: String {
        if case let .working(text) = model.phase { return text }
        return "启动中…"
    }

    private func smallButton(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .glassCard(radius: 12)
    }

    private func onLaunch() {
        if isLaunching { return }
        Haptics.medium()
        guard let t = target else {
            Haptics.light()
            showAppList = true
            return
        }

        let before = model.lastLaunchSeconds
        progress = 0.08

        Task {
            // 阶段一：隧道。没连上就自己连，连不上就停在这一步。
            await probe.autoStart()
            guard probe.isRunning else {
                withAnimation(.easeInOut(duration: 0.25)) { progress = 0.16 }
                return
            }
            withAnimation(.easeInOut(duration: 0.3)) { progress = 0.35 }

            // 阶段二：配对注入。
            model.launch(t)
            withAnimation(.easeInOut(duration: 0.3)) { progress = 0.55 }

            // 阶段三：等游戏起来，慢慢爬到 0.75，卡住就停在那儿。
            while isLaunching, progress < 0.75 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                withAnimation(.easeInOut(duration: 0.3)) {
                    progress = min(0.75, progress + 0.02)
                }
            }

            if model.lastLaunchSeconds != before {
                withAnimation(.easeInOut(duration: 0.3)) { progress = 1.0 }
                try? await Task.sleep(nanoseconds: 900_000_000)
                withAnimation(.easeOut(duration: 0.3)) { progress = 0 }
            }
        }
    }

    /// 快捷指令 / Siri 拉起来之后的接续：等列表拿到再点这一下。
    private func handlePendingLaunchIfNeeded() async {
        let defaults = UserDefaults.standard
        guard let payload = defaults.dictionary(forKey: "pendingLaunchRequest") else { return }
        defaults.removeObject(forKey: "pendingLaunchRequest")

        // 指令里带了名字就切过去，没带就用上次选中的那个。
        if let requested = payload["name"] as? String, !requested.isEmpty,
           let hit = model.apps.first(where: { $0.name.contains(requested) }) {
            targetBundleId = hit.bundleId
            targetName = hit.name
        }
        // 等界面把状态画出来，再触发，否则按钮还压在选择态上。
        try? await Task.sleep(nanoseconds: 350_000_000)
        onLaunch()
    }

    // MARK: - 署名

    private var footer: some View {
        VStack(spacing: 5) {
            Text("主人好穷，我经常没有大米饭吃。")
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(.secondary.opacity(0.55))
            Text("— 大肥鱼")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary.opacity(0.40))
            Text("抖音 83171618164 · 快手 xx1687684706")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.35))
                .padding(.top, 2)
            Text("QQ 群：1132412980")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.35))
            Text("github.com/Fengpooiiiu/fps-hud")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.30))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    // MARK: - 铭牌

    private var plaque: some View {
        let items: [(String, String)] = [
            ("设备", DeviceInfo.modelName),
            ("系统", "iPadOS \(DeviceInfo.systemVersion)"),
            ("架构", DeviceInfo.arch),
            ("内核", "Darwin \(DeviceInfo.darwin)"),
            ("软件", "FishHUD \(DeviceInfo.appVersion)"),
            ("屏幕", DeviceInfo.screenResolution),
        ]

        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3),
            alignment: .leading,
            spacing: 14
        ) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.0)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(item.1)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18)
    }

    // MARK: - 选应用

    private var appListSheet: some View {
        NavigationStack {
            List {
                ForEach(model.filteredApps.prefix(80)) { app in
                    Button {
                        Haptics.light()
                        targetBundleId = app.bundleId
                        targetName = app.name
                        showAppList = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                    .font(.system(size: 14))
                                Text(app.bundleId)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if app.bundleId == targetBundleId {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .searchable(text: $model.searchText, prompt: "搜名字或包名")
            .navigationTitle("选游戏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关") { showAppList = false }
                }
            }
            .task {
                if model.apps.isEmpty { await model.refreshApps() }
            }
        }
    }

    // MARK: - 引导

    private var guideSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    step(1, "开开发者模式", "设置 → 隐私与安全性 → 开发者模式，打开后重启一次。")
                    step(2, "连上隧道", "打开 FishHUD，隧道会自己连上（第一次会弹「添加 VPN 配置」，点允许）。如果这个包没有 VPN 权限（免费证书签的），点隧道状态灯选 WireGuard：装 WireGuard，导出配置导入，在里面点连接。")
                    step(3, "配对", "点上面「未配对」那张卡，然后去 设置 → 隐私与安全性 → 开发者模式 → 与 MetalHUD 配对，把 App 里的 6 位 PIN 填进去。")
                    step(4, "启动", "回到这一页，点「启动 和平精英」，面板会跟着游戏一起出来。")
                    Text("面板是苹果 Metal 运行时自己画的，报的是画面实际呈现的帧率，不是估出来的。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("怎么用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { showGuide = false }
                }
            }
        }
    }

    private func step(_ index: Int, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accent.opacity(0.85)))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(body)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 按下去缩一点，手感。
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 分享面板里的一份文件（WireGuard 配置）。
struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// 系统分享面板：把 FishHUD.conf 交给 WireGuard 导入。
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
