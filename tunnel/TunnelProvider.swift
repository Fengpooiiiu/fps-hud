import Foundation
import NetworkExtension

/// 内嵌隧道：把发往 10.7.0.1 的流量镜像回本机，让系统自己的 TCP 栈去接 RSD。
///
/// 做法沿用 LocalDevVPN（SideStore Team / jkcoxson，StosVPN License）：
/// 隧道里只放 10.7.0.1/32 这一个对端，设备地址是 10.7.1.1；
/// 收到包就把源 IP 和目的 IP 对调，原样写回隧道。
///
/// 于是 App 拨 10.7.0.1 时，包会变成「10.7.0.1 发往本机」，设备自己的 TCP 栈
/// 当成是本机收到连接，交给 49152 的监听；回包再镜像回去。握手、序列号、重传
/// 全由系统完成，扩展里一行 TCP 都不用写。
///
/// 校验和也不用重算：伪首部里源地址和目的地址只是换了位置，求和结果不变，
/// 所以原来的 IP 头和 TCP 校验和照样成立。
final class TunnelProvider: NEPacketTunnelProvider {

    private let ifaceIP = "10.7.1.1"
    private let peerIP = "10.7.0.1"

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let ipv4 = NEIPv4Settings(
            addresses: [ifaceIP],
            subnetMasks: ["255.255.255.255"]
        )
        // 只接管对端这一个地址，其余流量照旧走系统自己的网。
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: peerIP, subnetMask: "255.255.255.255")
        ]
        ipv4.excludedRoutes = [NEIPv4Route.default()]

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peerIP)
        settings.ipv4Settings = ipv4
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                completionHandler(error)
                return
            }
            self.reflect()
            completionHandler(nil)
        }
    }

    /// 镜像循环：把每个 IPv4 包的源地址和目的地址对调后写回隧道。
    private func reflect() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }

            var modified = packets
            for index in modified.indices
            where protocols[index].int32Value == AF_INET && modified[index].count >= 20 {
                modified[index].withUnsafeMutableBytes { bytes in
                    guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt32.self)
                    else { return }
                    let source = base[3]
                    let destination = base[4]
                    base[3] = destination
                    base[4] = source
                }
            }

            self.packetFlow.writePackets(modified, withProtocols: protocols)
            self.reflect()
        }
    }

    /// 消息通道留着做个活体检测。转不转发跟它无关，坏了也不影响。
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let alive = #"{"status":"ok","message":"provider_alive"}"#
        completionHandler?(Data(alive.utf8))
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}
