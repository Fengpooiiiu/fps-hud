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

        let ipv4 = NEIPv4Settings(
            addresses: ["10.7.0.2"],
            subnetMasks: ["255.255.255.0"]
        )
        // 只接管 10.7.0.0/24：RSD 的转发走这里，其他流量照旧。
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                completionHandler(error)
                return
            }
            let relay = TCPRelay(flow: self.packetFlow)
            self.relay = relay
            relay.start()
            completionHandler(nil)
        }
    }

    /// App 侧问诊断：收了多少包、看到几个 SYN、连本机成没成。
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let relay else {
            completionHandler?(Data("{\"error\":\"relay not started\"}".utf8))
            return
        }
        completionHandler?(relay.diagnostics())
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
