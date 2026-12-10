import SwiftUI
import Foundation

/// 一页搞定：连上 → 配对 → 选预设 → 启动游戏。
/// 原来那套卡片、Probe、截图、日志面板、多语言全砍了，只剩启动这件事需要的。
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var pairing = PairingController.shared
    @ObservedObject private var log = LogCenter.shared
    @Environment(\.scenePhase) private var scenePhase

    /// 上次启动过的应用，记住它就不用每次再挑。
    @AppStorage("targetBundleId") private var targetBundleId: String = ""
    @AppStorage("targetName") private var targetName: String = ""

    @State private var showAppList = false
    @State private var showAdvanced = false
    @State private var showGuide = false

    /// 和平精英。大多数情况靠名字也能认出来，这个 id 只是第一步的捷径。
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

    // MARK: - 主体

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    header
                    statusRow
                    launchCard
                    presetCard
                    advancedCard
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .task {
            model.bootstrap()
            if model.isPaired { await model.refreshApps() }
        }
        .onChange(of: scenePhase) { phase in
            // 从设置里配完对回来、或者从 VPN 切回来，都重新读一遍。
            if phase == .active { model.refreshVPN() }
        }
        .sheet(isPresented: $showAppList) { appListSheet }
        .sheet(isPresented: $showGuide) { guideSheet }
    }

    // MARK: - 头

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("帧率 HUD")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("用苹果自己的 Metal 面板看游戏帧率")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showGuide = true
            } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 两个状态

    private var statusRow: some View {
        HStack(spacing: 10) {
            // VPN：LocalDevVPN 不起，隧道就建不起来。
            Button {
                if model.vpn.isConnected {
                    model.refreshVPN()
                } else {
                    model.openVPN()
                }
            } label: {
                statusChip(
                    title: model.vpn.isConnected ? "VPN 已连" : "VPN 未连",
                    detail: model.vpn.isConnected
                        ? (model.vpn.tunnelAddress ?? "隧道已通")
                        : "点这里打开 LocalDevVPN",
                    good: model.vpn.isConnected
                )
            }
            .buttonStyle(.plain)

            // 配对：iOS 27 是在设置里点一下。
            Button {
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
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    // MARK: - 启动

    private var launchCard: some View {
        VStack(spacing: 10) {
            Button {
                if let t = target {
                    model.launch(t)
                } else {
                    showAppList = true
                }
            } label: {
                VStack(spacing: 5) {
                    Text(target == nil ? "先选一个游戏" : "启动 \(targetTitle)")
                        .font(.system(size: 19, weight: .semibold, design: .rounded))
                    Text(target == nil
                         ? "选好之后，每次从这里一键带 HUD 进游戏"
                         : "带帧率面板启动，游戏会自己跳出来")
                        .font(.system(size: 11.5))
                        .opacity(0.8)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 17)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(target == nil ? Color.gray.opacity(0.5) : Theme.accent)
                )
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Button {
                    showAppList = true
                } label: {
                    smallButton("换一个游戏", systemImage: "square.grid.2x2")
                }
                Button {
                    Task { await model.refreshApps() }
                } label: {
                    smallButton("刷新列表", systemImage: "arrow.clockwise")
                }
            }

            if let message = model.lastMessage, !message.isEmpty {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func smallButton(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
        )
    }

    // MARK: - 预设

    private var presetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("面板放哪")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                presetButton("右上·小", alignment: .topRight, scale: 0.22)
                presetButton("右上·中", alignment: .topRight, scale: 0.35)
                presetButton("左上·小", alignment: .topLeft, scale: 0.22)
            }

            Text("默认只用「FPS + 帧间隔 + GPU 时间」，字小、不挡准星。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func presetButton(_ title: String, alignment: MetalHUD.Alignment, scale: Double) -> some View {
        let selected = model.hud.alignment == alignment && abs(model.hud.scale - scale) < 0.005
        return Button {
            model.hud.alignment = alignment
            model.hud.scale = scale
            model.hud.layout = .fps
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selected ? Theme.accent.opacity(0.9) : Color.primary.opacity(0.06))
                )
                .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 细调

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showAdvanced.toggle() }
            } label: {
                HStack {
                    Text("细调")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if showAdvanced {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("大小")
                            .font(.system(size: 12))
                        Slider(value: $model.hud.scale, in: 0.1...1.0)
                        Text(String(format: "%.2f", model.hud.scale))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("位置")
                            .font(.system(size: 12))
                        Spacer()
                        Picker("位置", selection: $model.hud.alignment) {
                            ForEach(MetalHUD.Alignment.allCases) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    HStack {
                        Text("显示内容")
                            .font(.system(size: 12))
                        Spacer()
                        Picker("显示内容", selection: $model.hud.layout) {
                            ForEach(MetalHUD.Layout.allCases) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    Text("别人看不懂的项就别开了，面板越小越不碍事。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    // MARK: - 尾巴

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(log.lines.suffix(2).enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 选应用

    private var appListSheet: some View {
        NavigationStack {
            List {
                ForEach(model.filteredApps.prefix(80)) { app in
                    Button {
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

    // MARK: - 新手引导

    private var guideSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    step(1, "开开发者模式", "设置 → 隐私与安全性 → 开发者模式，打开后重启一次。")
                    step(2, "连上回环 VPN", "装 LocalDevVPN，打开点连接。它只转发本机端口，数据不出设备。")
                    step(3, "配对", "点上面「未配对」那张卡，然后去 设置 → 隐私与安全性 → 开发者模式 → 与 MetalHUD 配对，把 App 里的 6 位 PIN 填进去。")
                    step(4, "启动", "回到这一页，点「启动 和平精英」，面板会跟着游戏一起出来。")
                    Text("面板是苹果 Metal 运行时自己画的，报的是画面实际呈现的帧率，不是我们估出来的。")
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
