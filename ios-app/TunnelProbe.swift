import Foundation
import NetworkExtension
import SwiftUI

/// 内嵌隧道：打开 App 就自动连上，给启动流程用。
///
/// 扩展里不实现 TCP，只做地址镜像（做法取自 LocalDevVPN）：
/// 隧道里只放 10.7.0.1/32，设备地址 10.7.1.1，收到的包把源/目的 IP 对调写回去，
/// 剩下的握手、序列号、重传全交给系统的 TCP 栈。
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

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var detail: String = "还没连过"
    @Published private(set) var address: String?

    private var manager: NETunnelProviderManager?

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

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

    // MARK: - 状态

    /// 打开 App 时调用：已经连着就沿用，没连就自己连上。
    func autoStart() async {
        await refresh()
        if isRunning { return }
        await start()
    }

    func refresh() async {
        if manager == nil {
            let saved = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
            manager = saved.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == Self.resolvedProviderBundleId
            }
        }

        address = NetworkStatus.vpnState().tunnelAddress

        guard let manager else {
            phase = .idle
            detail = "还没有隧道配置"
            return
        }

        switch manager.connection.status {
        case .connected:
            phase = .running
            detail = "地址镜像 \(address ?? "10.7.1.1")"
        case .connecting, .reasserting:
            phase = .preparing
            detail = "正在连接"
        case .disconnecting:
            phase = .preparing
            detail = "正在断开"
        default:
            phase = .idle
            detail = address.map { "还没连 · \($0)" } ?? "还没连"
        }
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
        proto.serverAddress = "10.7.0.1"
        fresh.protocolConfiguration = proto
        fresh.localizedDescription = "FishHUD 内嵌隧道"
        fresh.isEnabled = true
        try await fresh.saveToPreferences()
        try await fresh.loadFromPreferences()
        manager = fresh
        return fresh
    }

    // MARK: - 启停

    func start() async {
        phase = .preparing
        detail = "正在写入 VPN 配置"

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

            // 只认 session.status 真的到 connected。
            let deadline = Date().addingTimeInterval(20)
            let startedAt = Date()
            var sawConnecting = false
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let status = mgr.connection.status
                if status == .connecting || status == .reasserting { sawConnecting = true }
                if status == .connected {
                    phase = .running
                    address = NetworkStatus.vpnState().tunnelAddress
                    detail = "地址镜像 \(address ?? "10.7.1.1")"
                    return
                }
                if status == .disconnected,
                   sawConnecting || Date().timeIntervalSince(startedAt) > 3 {
                    phase = .failed("隧道没起来")
                    detail = "设置 → 通用 → VPN 与设备管理，把 FishHUD 那条删掉再点重试"
                    return
                }
            }

            phase = .failed("20 秒没连上")
            detail = "点一下重试；还不行就把 FishHUD 那条 VPN 删掉重连"
        } catch {
            let text = String(describing: error)
            phase = .failed(text)
            detail = text
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        phase = .idle
        detail = "已停止"
        address = nil
    }
}
