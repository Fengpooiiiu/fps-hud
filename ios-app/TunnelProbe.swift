import Foundation
import NetworkExtension
import SwiftUI

/// 内嵌隧道：把发往 10.7.0.1 的连接转到本机 RSD，替掉 LocalDevVPN。
///
/// 这一步跟启动游戏无关，也不会改任何路由以外的设置。它的唯一作用是回答
/// 一个问题：这个描述文件签出来的包，能不能真的开起 Network Extension。
@MainActor
final class TunnelProbe: ObservableObject {

    static let shared = TunnelProbe()

    enum Phase: Equatable {
        case idle
        case preparing
        case running
        case failed(String)
    }

    /// 扩展的 bundle id。主 App 是 com.fishhud.hud，所以扩展是它加后缀。
    static let providerBundleId = "com.fishhud.hud.tunnel"

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var detail: String = "还没试过"
    @Published private(set) var statusLine: String = "—"
    @Published var diagnosticsText: String?

    private var manager: NETunnelProviderManager?

    private func findOrMakeManager() async throws -> NETunnelProviderManager {
        if let manager { return manager }

        let saved = try await NETunnelProviderManager.loadAllFromPreferences()
        if let hit = saved.first(where: { candidate in
            (candidate.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerBundleIdentifier == Self.providerBundleId
        }) {
            manager = hit
            return hit
        }

        let fresh = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.providerBundleId
        proto.serverAddress = "10.7.0.1"
        fresh.protocolConfiguration = proto
        fresh.localizedDescription = "FishHUD 内嵌隧道"
        fresh.isEnabled = true
        try await fresh.saveToPreferences()
        try await fresh.loadFromPreferences()
        manager = fresh
        return fresh
    }

    /// 问扩展要一份转发计数。卡在哪一步，看这里比猜快。
    func fetchDiagnostics() async -> String {
        guard let manager,
              let session = manager.connection as? NETunnelProviderSession else {
            return "隧道会话不可用"
        }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Data("stats".utf8)) { reply in
                    guard let reply, !reply.isEmpty else {
                        continuation.resume(returning: "扩展没回话。先把隧道停掉、再点启动，然后重新读一次；如果还是没有，多半是旧的扩展进程还占着这条 VPN 配置。")
                        return
                    }
                    continuation.resume(returning: String(decoding: reply, as: UTF8.self))
                }
            } catch {
                continuation.resume(returning: "发送失败：\(error.localizedDescription)")
            }
        }
    }

    /// 第一阶段用：只问一句 ping，看扩展活没活。
    func ping() async -> String {
        await send("ping")
    }

    private func send(_ text: String) async -> String {
        guard let manager,
              let session = manager.connection as? NETunnelProviderSession else {
            return "隧道会话不可用"
        }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Data(text.utf8)) { reply in
                    guard let reply, !reply.isEmpty else {
                        continuation.resume(returning: "扩展没回话")
                        return
                    }
                    continuation.resume(returning: String(decoding: reply, as: UTF8.self))
                }
            } catch {
                continuation.resume(returning: "发送失败：\(error.localizedDescription)")
            }
        }
    }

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
            phase = .running
            statusLine = "已请求启动，看系统有没有弹 VPN 提示"
        } catch {
            let text = String(describing: error)
            phase = .failed(text)
            detail = text
            statusLine = "起不来"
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
                }

                if let diagnosticsText = probe.diagnosticsText {
                    Text(diagnosticsText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(6)
                        .textSelection(.enabled)
                }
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
