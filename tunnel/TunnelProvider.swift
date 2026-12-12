import Foundation
import NetworkExtension

/// 内嵌隧道：把 10.7.0.0/24 收进来，再在扩展里把发往 10.7.0.1 的 TCP
/// 连接转到本机回环，替掉原来要手动打开的 LocalDevVPN。
///
/// 起不来的话，界面上的「打开 LocalDevVPN」还在，可以退回老路。
final class TunnelProvider: NEPacketTunnelProvider {

    private var relay: TCPRelay?

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")

        // 2.4.4 起隧道本地地址写成 10.7.9.44：卡上显示的网卡地址如果就是这个，
        // 说明跑的是这一版扩展写进去的设置，而不是旧进程留下的 10.7.0.2。
        let ipv4 = NEIPv4Settings(
            addresses: ["10.7.9.44"],
            subnetMasks: ["255.255.255.0"]
        )
        // 只接管 10.7.0.0/24：RSD 的转发走这里，其他流量照旧。
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1400

        // 2.4.5：先起转发，再写网络设置。
        //
        // 顺序换过来以后，网卡地址本身就是一位信号：
        //   网卡上出现 10.7.9.44 → relay.start() 返回过，转发没有卡死启动流程；
        //   一直停在「准备中」/20 秒不到 connected → relay.start() 根本没返回，
        //   卡住的就是它，跟消息通道无关。
        let relay = TCPRelay(flow: self.packetFlow)
        self.relay = relay
        relay.start()

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                completionHandler(error)
                return
            }
            completionHandler(nil)
        }
    }

    /// 第一阶段只做一件事：不管收到什么，先回一个固定 JSON。
    /// 能回，说明扩展活着、消息通道通；回不了，问题就在扩展加载或签名。
    /// 带 "stats" 的才回统计。
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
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
