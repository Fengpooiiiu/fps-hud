import Foundation
import NetworkExtension

/// 内嵌隧道：把 10.7.0.0/24 收进来，再在扩展里把发往 10.7.0.1 的 TCP
/// 连接转到本机回环，替掉原来要手动打开的 LocalDevVPN。
///
/// 2.4.7 起把网卡地址当成一条日志：
///   10.7.<消息位>.<转发位>
///   消息位 9 = 没收到过 App 消息，10 = handleAppMessage 跑过
///   转发位 44 刚起、46 收到包、47 解析出 TCP、48 看到 SYN、
///          49 发出过回包、50 连上 127.0.0.1、51 连 127.0.0.1 失败
/// App 只读地址就知道扩展内部走到哪一步，不依赖那两条不通的消息通道。
final class TunnelProvider: NEPacketTunnelProvider {

    private var relay: TCPRelay?

    private let stageQueue = DispatchQueue(label: "fishhud.tunnel.stage")
    private var messageStage = 9
    private var relayStage = 44

    private func makeSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
        let ipv4 = NEIPv4Settings(
            addresses: ["10.7.\(messageStage).\(relayStage)"],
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

    private func publish() {
        stageQueue.async { [weak self] in
            guard let self else { return }
            self.setTunnelNetworkSettings(self.makeSettings()) { _ in }
        }
    }

    private func markMessage() {
        stageQueue.async { [weak self] in
            guard let self, self.messageStage < 10 else { return }
            self.messageStage = 10
            self.setTunnelNetworkSettings(self.makeSettings()) { _ in }
        }
    }

    private func markRelay(_ step: Int) {
        stageQueue.async { [weak self] in
            guard let self, step > self.relayStage else { return }
            self.relayStage = step
            self.setTunnelNetworkSettings(self.makeSettings()) { _ in }
        }
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // 先起转发、再写网络设置：网卡地址出现，就说明 relay.start() 返回过。
        let relay = TCPRelay(flow: self.packetFlow) { [weak self] step in
            self?.markRelay(step)
        }
        self.relay = relay
        relay.start()

        setTunnelNetworkSettings(makeSettings()) { error in
            guard error == nil else {
                completionHandler(error)
                return
            }
            completionHandler(nil)
        }
    }

    /// 不管收到什么，先回一个固定 JSON；同时把消息位推到 10。
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        markMessage()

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
