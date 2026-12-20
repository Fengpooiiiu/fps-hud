import Foundation
import Network
import SwiftUI

/// 整体诊断：把签名、隧道、网关、配对、启动错误、日志一次跑一遍。
/// 每一项是 ✓ / ✗ + 一句人话；复制出去要能直接判断断在哪一段：
/// - 描述文件有、代码签名没有 → 签名工具把权限剥了
/// - 试连 49152 全超时 → 隧道没把包镜像回来
/// - 试连通、启动还失败 → 卡在配对 / RSD 握手
/// - 试连被拒 → 包到了但没有服务在听
@MainActor
final class OverallDiagnostics: ObservableObject {

    static let shared = OverallDiagnostics()

    struct Item: Identifiable {
        let id = UUID()
        let ok: Bool?
        let title: String
        let value: String
    }

    struct GatewayResult: Identifiable {
        let id = UUID()
        let host: String
        let ok: Bool?
        let text: String
        let ms: Int?
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var gateways: [GatewayResult] = []
    @Published private(set) var logTail: [String] = []
    @Published private(set) var reportText: String = ""
    @Published private(set) var running = false

    private init() {}

    func run(model: AppModel) async {
        guard !running else { return }
        running = true
        defer { running = false }

        let probe = TunnelProbe.shared
        let vpn = NetworkStatus.vpnState()

        // 确保 WireGuard 对端在听（幂等），这里能看到它的状态和收包时间。
        _ = Bridge.loopbackStart()

        // --- 签名 ---
        let appex = TunnelProbe.bundledAppexURL != nil
        let profileApp = TunnelProbe.appProfileEntitlement
        let profileExt = TunnelProbe.extensionProfileEntitlement
        let codeApp = TunnelProbe.appEntitlement
        let codeExt = TunnelProbe.extensionEntitlement

        // --- 候选网关（跟 Rust 那边一样：preferred + 惯用地址）---
        let preferred = NetworkStatus.host(model.gateway)
        var candidates: [String] = []
        for h in [preferred, "10.7.0.1", "10.7.0.2", "10.7.0.3", "10.0.0.1", "172.16.0.1"] where !h.isEmpty {
            if !candidates.contains(h) { candidates.append(h) }
            if candidates.count >= 6 { break }
        }

        let results = await Self.probeAll(candidates)
        gateways = results

        // --- 每项检查 ---
        var list: [Item] = []

        list.append(Item(
            ok: appex,
            title: "扩展在包内",
            value: appex ? "有（\(TunnelProbe.resolvedProviderBundleId)）" : "包里没有 FishHUDTunnel.appex"))

        let profileOK: Bool? = {
            if profileApp == .missing || profileExt == .missing { return false }
            if profileApp == .unknown && profileExt == .unknown { return nil }
            return true
        }()
        list.append(Item(
            ok: profileOK,
            title: "描述文件 NE 权限",
            value: "主 App \(profileApp.rawValue) · 扩展 \(profileExt.rawValue)"))

        let codeOK: Bool? = {
            if codeApp == .missing || codeExt == .missing { return false }
            if codeApp == .unknown && codeExt == .unknown { return nil }
            return true
        }()
        var codeValue = "主 App \(codeApp.rawValue) · 扩展 \(codeExt.rawValue)"
        if profileOK == true && codeOK == false {
            codeValue += "（描述文件有、代码签名没有：权限被签名工具剥了）"
        }
        list.append(Item(ok: codeOK, title: "代码签名 NE 权限", value: codeValue))

        // 隧道
        list.append(Item(
            ok: nil,
            title: "隧道方式",
            value: "\(probe.mode.title) → 生效 \(probe.effectiveMode.title)"))

        let phaseText: String
        switch probe.phase {
        case .idle: phaseText = "未连"
        case .preparing: phaseText = "连接中"
        case .running: phaseText = "已连"
        case .failed(let reason): phaseText = "失败（\(reason)）"
        case .needsWireGuard: phaseText = "未连（要走 WireGuard）"
        }
        list.append(Item(ok: probe.isRunning, title: "隧道状态", value: phaseText))

        list.append(Item(
            ok: vpn.isConnected,
            title: "utun 隧道接口",
            value: vpn.isConnected
                ? "\(vpn.interfaceName ?? "utun") · \(vpn.tunnelAddress ?? "—")"
                : "没有带地址的 utun 接口"))

        if let failure = probe.failure {
            list.append(Item(ok: false, title: "隧道失败原因", value: failure.detail))
        }

        let lbError = Bridge.loopbackError
        let lastPacket = Bridge.loopbackLastPacket
        let lastText: String
        if lastPacket == 0 {
            lastText = "还没收过包"
        } else {
            let age = max(0, Int(Date().timeIntervalSince1970) - Int(lastPacket))
            lastText = "最后收包 \(age) 秒前"
        }
        list.append(Item(
            ok: lbError.isEmpty,
            title: "WireGuard 对端",
            value: "127.0.0.1:51821 · \(lbError.isEmpty ? "正常" : lbError) · \(lastText)"))

        list.append(Item(
            ok: nil,
            title: "候选网关",
            value: candidates.joined(separator: ", ")))

        // 配对
        let paired = PairingController.hasPairingFile
        list.append(Item(
            ok: paired,
            title: "配对",
            value: paired ? "已配对（\(PairingController.pairingFilePath)）" : "未配对"))

        // 最近错误
        var lastError = model.lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if case let .failed(message) = model.phase, !message.isEmpty {
            lastError = message
        }
        list.append(Item(
            ok: lastError.isEmpty ? true : false,
            title: "最近错误",
            value: lastError.isEmpty ? "无" : lastError))

        items = list

        // 日志尾巴
        let tail = Array(LogCenter.shared.lines.suffix(20))
        logTail = tail

        // 复制用的整段文本
        var lines: [String] = []
        lines.append("FishHUD \(DeviceInfo.appVersion) · \(DeviceInfo.machine) · iPadOS \(DeviceInfo.systemVersion)")
        for item in list {
            lines.append("[\(item.title)] \(item.value)")
        }
        lines.append("[试连 49152]")
        if results.isEmpty {
            lines.append("  （没有候选）")
        }
        for g in results {
            lines.append("  \(g.host):49152 \(g.text)" + (g.ms.map { " \($0)ms" } ?? ""))
        }
        lines.append("[日志]")
        lines.append(contentsOf: tail)
        reportText = lines.joined(separator: "\n")
    }

    // MARK: - 试连

    private nonisolated static func probeAll(_ hosts: [String]) async -> [GatewayResult] {
        await withTaskGroup(of: (Int, GatewayResult).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask {
                    (index, await tcpProbe(host: host, port: 49152))
                }
            }
            var out = hosts.map { GatewayResult(host: $0, ok: nil, text: "未测", ms: nil) }
            for await (index, result) in group where out.indices.contains(index) {
                out[index] = result
            }
            return out
        }
    }

    /// TCP 连一下 host:port，最多等 timeout；返回 通 / 超时 / 拒绝 / 错误 + 耗时。
    private nonisolated static func tcpProbe(host: String, port: UInt16, timeout: TimeInterval = 2.5) async -> GatewayResult {
        let started = Date()
        return await withCheckedContinuation { (continuation: CheckedContinuation<GatewayResult, Never>) in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: GatewayResult(host: host, ok: false, text: "端口不对", ms: nil))
                return
            }
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let once = OnceFlag()
            let queue = DispatchQueue(label: "fishhud.diag.probe")
            let finish: (Bool?, String) -> Void = { ok, text in
                guard once.claim() else { return }
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                continuation.resume(returning: GatewayResult(host: host, ok: ok, text: text, ms: ms))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.cancel()
                    finish(true, "通")
                case .waiting(let error):
                    if case .posix(let code) = error, code == .ECONNREFUSED {
                        conn.cancel()
                        finish(false, "拒绝")
                    }
                case .failed(let error):
                    conn.cancel()
                    if case .posix(let code) = error {
                        switch code {
                        case .ECONNREFUSED: finish(false, "拒绝")
                        case .ETIMEDOUT: finish(false, "超时")
                        default: finish(false, "错误 \(code.rawValue)")
                        }
                    } else {
                        finish(false, "错误")
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                conn.cancel()
                finish(nil, "超时")
            }
        }
    }

    /// 一组回调里只让第一个生效（续体只能 resume 一次）。
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
    }
}

// MARK: - 诊断页

struct OverallDiagnosticsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var diag = OverallDiagnostics.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dayMode") private var dayMode: Bool = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("FishHUD \(DeviceInfo.appVersion) · \(DeviceInfo.machine) · iPadOS \(DeviceInfo.systemVersion)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if diag.running {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在检查…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }

                    ForEach(diag.items) { item in
                        row(ok: item.ok, title: item.title, value: item.value)
                    }

                    if !diag.gateways.isEmpty {
                        sectionTitle("试连 49152")
                        ForEach(diag.gateways) { g in
                            row(ok: g.ok,
                                title: "\(g.host):49152",
                                value: g.text + (g.ms.map { " · \($0)ms" } ?? ""))
                        }
                    }

                    if !diag.logTail.isEmpty {
                        sectionTitle("日志（最后 20 行）")
                        Text(diag.logTail.joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 8) {
                        Button {
                            Haptics.light()
                            Task { await diag.run(model: model) }
                        } label: {
                            actionButton("重新检查", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptics.light()
                            UIPasteboard.general.string = diag.reportText
                            copied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_600_000_000)
                                copied = false
                            }
                        } label: {
                            actionButton(copied ? "已复制" : "复制全部",
                                         systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 4)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("整体诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await diag.run(model: model) }
        }
        .preferredColorScheme(dayMode ? .light : .dark)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 6)
    }

    private func row(ok: Bool?, title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ok == true ? "checkmark.circle.fill"
                    : (ok == false ? "xmark.octagon.fill" : "info.circle"))
                .font(.system(size: 14))
                .foregroundStyle(ok == true ? Theme.good
                                  : (ok == false ? Theme.warn : Color.secondary))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(value)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
    }

    private func actionButton(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .glassCard(radius: 12)
    }
}
