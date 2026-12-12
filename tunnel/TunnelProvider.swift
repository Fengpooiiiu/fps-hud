import Foundation
import NetworkExtension

/// 最小隧道，只用来验证签名之后这条 Packet Tunnel 能不能真的建起来。
///
/// 它不转发任何流量，也不碰 RSD：只把 10.7.0.0/24 指进隧道，
/// 其余流量照旧走 Wi-Fi。起得来，就说明扩展 target 签上了、
/// Network Extension 权限真的生效；起不来，问题在签名，不在代码。
final class TunnelProvider: NEPacketTunnelProvider {

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")

        let ipv4 = NEIPv4Settings(
            addresses: ["10.7.0.2"],
            subnetMasks: ["255.255.255.0"]
        )
        // 只接管 10.7.0.0/24，和 LocalDevVPN 的做法一致；别的流量不碰。
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { error in
            completionHandler(error)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}
