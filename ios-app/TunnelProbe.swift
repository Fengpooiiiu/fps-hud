import Foundation
import Network
import NetworkExtension
import SwiftUI

/// 内嵌隧道：把发往 10.7.0.1 的连接转到本机 RSD，替掉 LocalDevVPN。
///
/// 2.4.4 起这一块只做诊断：把真实会话状态、真实 provider id、真实签名标识、
/// 试连结果都摆出来，不再拿「已请求启动」当「已连上」。
@MainActor
final class TunnelProbe: ObservableObject {

    static let shared = TunnelProbe()

    enum Phase: Equatable {
        case idle
        case preparing
        case running
        case failed(String)
    }

    /// 扩展 bundle id 的兜底值。实际用 `resolvedProviderBundleId`，因为全能签
    /// 重签名有可能改写 bundle id，写死的话会指到一条根本不存在的扩展。
    static let fallbackProviderBundleId = "com.fishhud.hud.tunnel"

    static let tunnelGateway = "10.7.0.1"
    static let tunnelPort: UInt16 = 49152

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var detail: String = "还没试过"
    @Published private(set) var statusLine: String = "—"
    @Published private(set) var snapshot: String = ""
    @Published var diagnosticsText: String?
    @Published var connectText: String?

    private var manager: NETunnelProviderManager?

    // MARK: - 标识

    /// 安装后的 appex 真实 CFBundleIdentifier，读不到才退回硬编码。
    static var resolvedProviderBundleId: String {
        if let url = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil),
           let appex = items.first(where: { $0.pathExtension == "appex" }),
           let info = Bundle(url: appex),
           let id = info.bundleIdentifier {
            return id
        }
        return fallbackProviderBundleId
    }

    static var appexURL: URL? {
        guard let url = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)
        else { return nil }
        return items.first { $0.pathExtension == "appex" }
    }

    /// 从 embedded.mobileprovision 里抠出 application-identifier。
    /// 描述文件是 CMS 包着的明文 plist，截 <?xml 到 </plist> 就能解析。
    static func provisioningAppId(at url: URL?) -> String {
        guard let url,
              let data = FileManager.default.contents(atPath: url.path),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else { return "无" }
        let slice = String(text[start.lowerBound..<end.upperBound])
        guard let plistData = slice.data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let appId = entitlements["application-identifier"] as? String
        else { return "无" }
        let ne = entitlements["com.apple.developer.networking.networkextension"] as? [String]
        let flag = (ne?.isEmpty == false) ? "NE✓" : "NE✗"
        return "\(appId) \(flag)"
    }

    static func stageName(_ step: Int) -> String {
        switch step {
        case 44: return "刚起"
        case 46: return "packetFlow 收到过包"
        case 47: return "解析出 IPv4/TCP，目标在我们的网段"
        case 48: return "看到 SYN"
        case 49: return "回包写进过 packetFlow"
        case 50: return "连上 127.0.0.1"
        case 51: return "连 127.0.0.1 失败"
        case 55: return "回包 IP 头校验和自检没过，没发出去"
        case 57: return "回包 TCP 校验和自检没过，没发出去"
        case 62: return "回包发了，系统接受了"
        case 63: return "回包发了，系统拒了（writePackets 返回 false）"
        default: return step < 46 ? "刚起" : "更靠后（\(step)）"
        }
    }

    // MARK: - 状态

    static func describe(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: return "invalid"
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reasserting: return "reasserting"
        case .disconnecting: return "disconnecting"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// 把现在能看到的真实信息拼成一块，给卡片显示用。
    func refreshSnapshot() async {
        var lines: [String] = []

        if manager == nil {
            let saved = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
            manager = saved.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == Self.resolvedProviderBundleId
            }
        }

        if let manager {
            lines.append("session: \(Self.describe(manager.connection.status))")
            if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                lines.append("配置里的 provider: \(proto.providerBundleIdentifier ?? "—")")
            } else {
                lines.append("配置: 不是 Packet Tunnel")
            }
        } else {
            lines.append("session: 还没有配置")
        }

        lines.append("appex 实际 id: \(Self.resolvedProviderBundleId)")
        if let appex = Self.appexURL {
            let info = Bundle(url: appex)?.infoDictionary
            let short = info?["CFBundleShortVersionString"] as? String ?? "—"
            let build = info?["CFBundleVersion"] as? String ?? "—"
            lines.append("appex 版本: \(short) (\(build))")
            lines.append("appex 签名: \(Self.provisioningAppId(at: appex.appendingPathComponent("embedded.mobileprovision")))")
        } else {
            lines.append("appex: 不在 PlugIns 里")
        }
        lines.append("app 签名: \(Self.provisioningAppId(at: Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")))")

        let vpn = NetworkStatus.vpnState()
        if let address = vpn.tunnelAddress {
            lines.append("隧道网卡: \(vpn.interfaceName ?? "?") \(address)")
            let parts = address.split(separator: ".").compactMap { Int($0) }
            if address == "10.7.1.1" {
                lines.append("模式: 地址镜像（和 LocalDevVPN 同款），TCP 交给系统")
            } else if parts.count == 4, parts[0] == 10, parts[1] == 7, parts[2] >= 9 {
                lines.append("消息: " + (parts[2] >= 10 ? "handleAppMessage 跑过" : "没收到过 App 消息"))
                lines.append("转发: 第 \(parts[3]) 步 " + TunnelProbe.stageName(parts[3]))
            } else {
                lines.append("→ 不是 10.7.x.y 这种地址，跑的是别的扩展")
            }
        } else {
            lines.append("隧道网卡: 没有")
        }

        snapshot = lines.joined(separator: "\n")
    }

    // MARK: - 管理器

    private func findOrMakeManager() async throws -> NETunnelProviderManager {
        if let manager { return manager }

        let providerId = Self.resolvedProviderBundleId
        let saved = try await NETunnelProviderManager.loadAllFromPreferences()
        if let hit = saved.first(where: { candidate in
            (candidate.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerBundleIdentifier == providerId
        }) {
            manager = hit
            return hit
        }

        let fresh = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerId
        proto.serverAddress = Self.tunnelGateway
        fresh.protocolConfiguration = proto
        fresh.localizedDescription = "FishHUD 内嵌隧道"
        fresh.isEnabled = true
        try await fresh.saveToPreferences()
        try await fresh.loadFromPreferences()
        manager = fresh
        return fresh
    }

    // MARK: - 消息

    /// 问扩展要一份转发计数。卡在哪一步，看这里比猜快。
    func fetchDiagnostics() async -> String {
        let text = await send("stats")
        await refreshSnapshot()
        return text
    }

    /// 第一阶段用：只问一句 ping，看扩展活没活。
    func ping() async -> String {
        let text = await send("ping")
        await refreshSnapshot()
        return text
    }

    /// 不吞错误：抛就写抛的，回 nil 就明写 nil。
    private func send(_ text: String) async -> String {
        guard let manager else {
            return "没有配置对象，先点启动"
        }
        guard let session = manager.connection as? NETunnelProviderSession else {
            return "会话不是 NETunnelProviderSession（status=\(Self.describe(manager.connection.status))）"
        }

        let statusBefore = Self.describe(manager.connection.status)
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Data(text.utf8)) { reply in
                    if let reply, !reply.isEmpty {
                        continuation.resume(returning: String(decoding: reply, as: UTF8.self))
                    } else if let reply {
                        continuation.resume(returning: "reply 是空 Data（\(reply.count) 字节），发送前 status=\(statusBefore)")
                    } else {
                        continuation.resume(returning: "nil：没有 reply，也没有 error（发送前 status=\(statusBefore)）")
                    }
                }
            } catch {
                continuation.resume(returning: "抛出异常：\(String(describing: error))")
            }
        }
    }

    // MARK: - 试连

    /// 直连 10.7.0.1:49152。连上或者被立刻拒绝，都说明隧道侧有回应；
    /// 一直超时说明包没进隧道，或者扩展没回包。
    func connectTest() async -> String {
        let started = Date()
        let host = NWEndpoint.Host(Self.tunnelGateway)
        guard let port = NWEndpoint.Port(rawValue: Self.tunnelPort) else { return "端口写错了" }
        let connection = NWConnection(host: host, port: port, using: .tcp)

        let result: String = await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false

            func finish(_ text: String) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                connection.cancel()
                continuation.resume(returning: text)
            }

            func elapsed() -> Int { Int(Date().timeIntervalSince(started) * 1000) }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish("连上了（\(elapsed()) ms）")
                case .failed(let error):
                    finish("失败（\(elapsed()) ms）：\(error.localizedDescription)")
                case .waiting(let error):
                    finish("等不到（\(elapsed()) ms）：\(error.localizedDescription)")
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                finish("超时：5 秒没有回应")
            }
        }

        connectText = "试连 \(Self.tunnelGateway):\(Self.tunnelPort) → \(result)"
        return result
    }

    // MARK: - 启停

    func start() async {
        phase = .preparing
        detail = "正在写入 VPN 配置"
        connectText = nil

        do {
            let mgr = try await findOrMakeManager()
            mgr.isEnabled = true
            try await mgr.saveToPreferences()
            try await mgr.loadFromPreferences()

            guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else {
                phase = .failed("配置类型不对")
                detail = "读出来的配置不是 Packet Tunnel"
                return
            }

            detail = "扩展：\(proto.providerBundleIdentifier ?? "—")"
            try mgr.connection.startVPNTunnel()

            // 只认 session.status 真的到 connected，不再拿「调用没报错」当已启动。
            let deadline = Date().addingTimeInterval(20)
            let startedAt = Date()
            var sawConnecting = false
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let status = mgr.connection.status
                statusLine = "session: \(Self.describe(status))"
                if status == .connecting { sawConnecting = true }
                if status == .connected {
                    phase = .running
                    statusLine = "已连上"
                    detail = "扩展：\(proto.providerBundleIdentifier ?? "—")"
                    await refreshSnapshot()
                    return
                }
                if status == .disconnected,
                   sawConnecting || Date().timeIntervalSince(startedAt) > 3 {
                    phase = .failed("session=disconnected")
                    detail = "session=disconnected（系统没给出原因）"
                    await refreshSnapshot()
                    return
                }
            }

            phase = .failed("20 秒没到 connected")
            detail = "session: \(Self.describe(mgr.connection.status))，没有等到 connected"
            await refreshSnapshot()
        } catch {
            let text = String(describing: error)
            phase = .failed(text)
            detail = text
            statusLine = "起不来"
            await refreshSnapshot()
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        phase = .idle
        detail = "已停止"
        statusLine = "—"
    }
}

/// 界面上的那一张小卡。放最底下，用来做一次性的验证。
struct TunnelProbeCard: View {
    @ObservedObject private var probe = TunnelProbe.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
                Text("内嵌隧道")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 6)
                Text(stateLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(stateColor)
            }

            Text("启动之后 App 直接连 10.7.0.1，不用再手动开 LocalDevVPN。它转发的是本机 RSD 那一条，别的流量不碰。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(probe.detail)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            if !probe.snapshot.isEmpty {
                Text(probe.snapshot)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(20)
                    .textSelection(.enabled)
            }

            if probe.phase == .running {
                HStack(spacing: 14) {
                    Button {
                        Task {
                            let raw = await probe.ping()
                            probe.diagnosticsText = "ping → \(raw)"
                        }
                    } label: {
                        Text("测扩展是否活着")
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task {
                            let raw = await probe.fetchDiagnostics()
                            probe.diagnosticsText = raw
                        }
                    } label: {
                        Text("读取隧道诊断")
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await probe.refreshSnapshot() }
                    } label: {
                        Text("刷新状态")
                    }
                    .buttonStyle(.plain)
                }
            }

            if let diagnosticsText = probe.diagnosticsText {
                Text(diagnosticsText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .textSelection(.enabled)
            }

            Button {
                Task { _ = await probe.connectTest() }
            } label: {
                Text("试连 10.7.0.1:49152")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )

            if let connectText = probe.connectText {
                Text(connectText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            Button {
                Haptics.light()
                Task {
                    if probe.phase == .running {
                        probe.stop()
                    } else {
                        await probe.start()
                    }
                }
            } label: {
                Text(probe.phase == .running ? "停止隧道" : "启动内嵌隧道")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Theme.accent.opacity(0.16))
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18)
        .task { await probe.refreshSnapshot() }
    }

    private var stateLabel: String {
        switch probe.phase {
        case .idle: return "未启动"
        case .preparing: return "准备中"
        case .running: return "已启动"
        case .failed: return "失败"
        }
    }

    private var stateColor: Color {
        switch probe.phase {
        case .idle: return .secondary
        case .preparing: return Theme.accent
        case .running: return .green
        case .failed: return .red
        }
    }
}
