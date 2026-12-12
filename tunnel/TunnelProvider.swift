import Foundation
import NetworkExtension

/// 内嵌隧道：把 10.7.0.0/24 收进来，再在扩展里把发往 10.7.0.1 的 TCP
/// 连接转到本机回环，替掉原来要手动打开的 LocalDevVPN。
///
/// 起不来的话，界面上的「打开 LocalDevVPN」还在，可以退回老路。
final class TunnelProvider: NEPacketTunnelProvider {

    private var relay: TCPRelay?

    /// 当前网卡地址的最后一位，用来当「日志」用：
    /// 44 基础、45 handleAppMessage 跑过、46 packetFlow 收到过包。
    /// App 那边只要读网卡地址，就知道扩展内部走到哪一步了。
    private var stage = 44
    private let stageQueue = DispatchQueue(label: "fishhud.tunnel.stage")

    private func makeSettings(_ lastOctet: Int) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
        let ipv4 = NEIPv4Settings(
            addresses: ["10.7.9.\(lastOctet)"],
            subnetMasks: ["255.255.255.0"]
        )
        // 只接管 10.7.0.0/24：RSD 的转发走这里，其他流量照旧。
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1400
        return settings
    }

    /// 把状态写进网卡地址。只往前走，不回头。
    private func mark(_ next: Int) {
        stageQueue.async { [weak self] in
            guard let self, next > self.stage else { return }
            self.stage = next
            let settings = self.makeSettings(next)
            self.setTunnelNetworkSettings(settings) { _ in }
        }
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // 2.4.5 起先起转发、再写网络设置：网卡地址出现，就说明 relay.start()
        // 返回过，启动流程没被卡住。
        let relay = TCPRelay(flow: self.packetFlow, onFirstPacket: { [weak self] in
            self?.mark(46)
        })
        self.relay = relay
        relay.start()

        setTunnelNetworkSettings(makeSettings(stage)) { error in
            guard error == nil else {
                completionHandler(error)
                return
            }
            completionHandler(nil)
        }
    }

    /// 不管收到什么，先回一个固定 JSON。2.4.6 起在回之前把网卡地址推到
    /// 10.7.9.45：App 读得到这个地址，就证明 handler 真的跑过，问题只在回包。
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        mark(45)

        let text = String(decoding: messageData, as: UTF8.self)
        if text == "stats", let relay {
            completionHandler?(relay.diagnostics())
            return
        }
        let alive = #"{"status":"ok","message":"provider_alive"}"#
        completionHandler?(Data(alive.utf8))
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        relay?.shutdown()
        relay = nil
        completionHandler()
    }
}
