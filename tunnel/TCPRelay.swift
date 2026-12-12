import Foundation
import Darwin
import NetworkExtension

/// 隧道里跑的极简 TCP 转发。
///
/// 为什么需要它：
/// App 进程不能直连 127.0.0.1 上的 RSD（`remotepairingdeviced` 会判定成
/// 非法连接，把整条控制通道掐掉），所以必须由扩展来转一手。做法和
/// LocalDevVPN 一样：隧道把 10.7.0.0/24 收进来，扩展在这里把每一个发往
/// 10.7.0.1:port 的 TCP 连接，接到 127.0.0.1:port 上去。
///
/// 代价是得自己实现一遍 TCP 握手与分段。这里刻意做得很薄：
/// 只做三次握手、数据转发、FIN/RST，不做重传与拥塞控制。
/// 对端是本机回环，丢包与乱序实际不会发生；真出了意外，对端会自己断掉，
/// 下一次启动重新握手即可，不会把设备卡在某个半开连接里。
final class TCPRelay {

    /// 隧道内我们的地址，也是给客户端的源地址。
    /// 回包的源地址必须等于 App 拨的那个地址（10.7.0.1）。
    /// 之前一直用设备自己的隧道地址做源，App 收到来源对不上的 SYN-ACK 会直接丢掉，
    /// 表现就是连接一路超时。
    private let localAddress: UInt32 = 0x0A070001   // 10.7.0.1
    /// 被拨的网关地址：所有发到它的连接都转到本机回环。
    private let gatewayAddress: UInt32 = 0x0A070001 // 10.7.0.1

    private let queue = DispatchQueue(label: "fishhud.relay")
    private let flow: NEPacketTunnelFlow
    private var connections: [String: Connection] = [:]

    // 诊断计数：App 侧通过 handleAppMessage 读走，用来看卡在哪一步。
    private var statPackets = 0
    /// packetFlow 收到的原始包数，不做任何过滤；收包验证只看这个。
    private var statPacketsRaw = 0
    private var statSyn = 0
    private var statConnectOK = 0
    private var statConnectFail = 0
    private var statToLocal = 0
    private var statFromLocal = 0
    private var lastError = "—"
    private var lastTarget = "—"

    /// 转发走到哪一步的回调，扩展会把它写进网卡地址，当现成的日志用。
    private let onStage: ((Int) -> Void)?
    private var reportedFirstPacket = false

    init(flow: NEPacketTunnelFlow, onStage: ((Int) -> Void)? = nil) {
        self.flow = flow
        self.onStage = onStage
    }

    // MARK: - 入口

    func start() {
        readLoop()
    }

    private func readLoop() {
        flow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            if !packets.isEmpty, !self.reportedFirstPacket {
                self.reportedFirstPacket = true
                self.onStage?(46)
            }
            for packet in packets {
                self.queue.async {
                    self.statPacketsRaw += 1
                    self.handle(packet: packet)
                }
            }
            self.readLoop()
        }
    }

    func shutdown() {
        queue.async {
            for connection in self.connections.values { connection.close() }
            self.connections.removeAll()
        }
    }

    // MARK: - 收包

    func diagnostics() -> Data {
        let payload: [String: Any] = [
            "packets": statPackets,
            "packetsRaw": statPacketsRaw,
            "syn": statSyn,
            "connectOK": statConnectOK,
            "connectFail": statConnectFail,
            "toLocal": statToLocal,
            "fromLocal": statFromLocal,
            "connections": connections.count,
            "lastError": lastError,
            "lastTarget": lastTarget
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    fileprivate func markStage(_ step: Int) {
        onStage?(step)
    }

    fileprivate func noteConnectSucceeded(_ target: String) {
        statConnectOK += 1
        lastTarget = target
        lastError = "—"
    }

    fileprivate func noteConnectFailed(_ target: String, _ error: String) {
        statConnectFail += 1
        lastTarget = target
        lastError = error
    }

    fileprivate func note(_ kind: String) {
        switch kind {
        case "toLocal": statToLocal += 1
        case "fromLocal": statFromLocal += 1
        default: break
        }
    }

    private func handle(packet: Data) {
        statPackets += 1
        guard let frame = IPv4Packet(data: packet), frame.protocolNumber == 6 else { return }
        guard let tcp = TCPHeader(bytes: packet, offset: Int(frame.headerLength)) else { return }
        // 整个 10.7.0.0/24 都算我们的：App 先拨 10.7.0.1，失败会退到 .2 / .3，
        // 而这些地址在 iOS 看来有些会被当成隧道端点，不一定都能进 packetFlow。
        guard (frame.destination & 0xFFFFFF00) == 0x0A070000 else { return }
        onStage?(47)

        let key = "\(frame.source):\(tcp.sourcePort):\(tcp.destinationPort)"

        if tcp.isReset {
            if let existing = connections.removeValue(forKey: key) { existing.close() }
            return
        }

        if tcp.isSyn && !tcp.isAck {
            statSyn += 1
            onStage?(48)
            if let existing = connections.removeValue(forKey: key) { existing.close() }
            let connection = Connection(
                relay: self,
                key: key,
                clientAddress: frame.source,
                clientPort: tcp.sourcePort,
                servicePort: tcp.destinationPort,
                initialClientSequence: tcp.sequence
            )
            connections[key] = connection
            connection.acceptSyn()
            return
        }

        guard let connection = connections[key] else {
            // 不是我们认识的连接：回一个 RST，别让对端傻等。
            sendReset(to: frame.source, port: tcp.sourcePort, fromPort: tcp.destinationPort,
                      clientSequence: tcp.sequence, clientAcknowledges: tcp.acknowledgment)
            return
        }

        connection.handle(tcp: tcp, payload: tcp.payload(in: packet))

        if connection.isFinished {
            connections.removeValue(forKey: key)
        }
    }

    // MARK: - 发包

    fileprivate func send(_ connection: Connection, payload: Data, flags: UInt8) {
        let packet = buildPacket(
            destination: connection.clientAddress,
            destinationPort: connection.clientPort,
            sourcePort: connection.servicePort,
            sequence: connection.nextSequence,
            acknowledgment: connection.nextClientSequence,
            flags: flags,
            payload: payload
        )
        var advance = UInt32(payload.count)
        if flags & 0x02 != 0 || flags & 0x01 != 0 { advance &+= 1 }
        connection.nextSequence = connection.nextSequence &+ advance
        write(packet)
    }

    fileprivate func sendReset(to destination: UInt32, port: UInt16, fromPort: UInt16,
                               clientSequence: UInt32, clientAcknowledges: UInt32) {
        var header = Data()
        _ = header.appendTCP(sourcePort: fromPort, destinationPort: port,
                             sequence: 0, acknowledgment: clientSequence &+ 1,
                             flags: 0x14, window: 0)
        let packet = wrap(payload: header, destination: destination,
                          source: localAddress, protocolNumber: 6)
        write(packet)
    }

    private func write(_ packet: Data) {
        onStage?(49)

        // 发之前先自检：校验和不对的话包会被系统静默丢掉，外面只看到超时。
        guard packet.count >= 40 else {
            onStage?(55)
            return
        }
        let ipHeaderOK = packet.subdata(in: 0 ..< 20).ipChecksum() == 0
        guard ipHeaderOK else {
            onStage?(55)
            return
        }
        let source = packet.uint32(at: 12)
        let destination = packet.uint32(at: 16)
        let stored = UInt16(packet[36]) << 8 | UInt16(packet[37])
        let computed = packet.tcpChecksum(source: source, destination: destination,
                                          tcpOffset: 20, tcpLength: packet.count - 20)
        guard stored == computed else {
            onStage?(57)
            return
        }

        let accepted = flow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)])
        onStage?(accepted ? 62 : 63)
    }

    // MARK: - 组包

    private func buildPacket(destination: UInt32, destinationPort: UInt16,
                             sourcePort: UInt16, sequence: UInt32, acknowledgment: UInt32,
                             flags: UInt8, payload: Data) -> Data {
        var segment = Data()
        segment.appendTCP(sourcePort: sourcePort, destinationPort: destinationPort,
                          sequence: sequence, acknowledgment: acknowledgment,
                          flags: flags, window: 65_535, payload: payload)
        return wrap(payload: segment, destination: destination, source: localAddress,
                    protocolNumber: 6, destinationPort: destinationPort, sourcePort: sourcePort)
    }

    private func wrap(payload: Data, destination: UInt32, source: UInt32,
                      protocolNumber: UInt8,
                      destinationPort: UInt16 = 0, sourcePort: UInt16 = 0) -> Data {
        var packet = Data()
        packet.appendIPv4Header(source: source, destination: destination,
                                protocolNumber: protocolNumber, payloadLength: UInt16(payload.count))
        packet.append(payload)
        if protocolNumber == 6 {
            // TCP 校验和覆盖伪首部，必须在整包拼好之后回填。
            let checksum = packet.tcpChecksum(source: source, destination: destination,
                                              tcpOffset: 20, tcpLength: payload.count)
            packet.replaceSubrange(20 + 16 ..< 20 + 18, with: withUnsafeBytes(of: checksum.bigEndian) { Data($0) })
        }
        return packet
    }
}

// MARK: - 单条连接

private final class Connection {

    enum State { case handshake, open, closing, closed }

    let key: String
    let clientAddress: UInt32
    let clientPort: UInt16
    let servicePort: UInt16

    var state: State = .handshake
    var isFinished = false

    fileprivate var nextSequence: UInt32
    fileprivate var nextClientSequence: UInt32

    private weak var relay: TCPRelay?
    private let socketQueue = DispatchQueue(label: "fishhud.relay.socket")
    private var socketFD: Int32 = -1
    private var closed = false

    init(relay: TCPRelay, key: String, clientAddress: UInt32, clientPort: UInt16,
         servicePort: UInt16, initialClientSequence: UInt32) {
        self.relay = relay
        self.key = key
        self.clientAddress = clientAddress
        self.clientPort = clientPort
        self.servicePort = servicePort
        // 序列号从随机起点开始，避免和对端的历史连接撞上。
        self.nextSequence = UInt32.random(in: 1 ... 0x7FFF_FFFF)
        self.nextClientSequence = initialClientSequence &+ 1
    }

    // MARK: 握手

    func acceptSyn() {
        relay?.send(self, payload: Data(), flags: 0x12) // SYN + ACK
        state = .open

        socketQueue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.connectLocal()
        }
    }

    private func connectLocal() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { finish(); return }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = servicePort.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            relay?.noteConnectFailed("127.0.0.1:\(servicePort)", String(cString: strerror(code)))
            relay?.markStage(51)
            // 连不上就直接回 RST，让 App 立刻失败，不必等满超时。
            relay?.send(self, payload: Data(), flags: 0x14)
            finish()
            return
        }

        socketFD = fd
        relay?.noteConnectSucceeded("127.0.0.1:\(servicePort)")
        relay?.markStage(50)
        readFromLocal(fd)
    }

    // MARK: 对端 → 本机

    func handle(tcp: TCPHeader, payload: Data) {
        if tcp.isAck {
            // 我们的数据没有重传队列，ACK 只用来确认对端收到了 FIN。
        }
        if !payload.isEmpty {
            nextClientSequence = tcp.sequence &+ UInt32(payload.count)
            let fd = socketFD
            if fd >= 0 {
                socketQueue.async {
                    payload.withUnsafeBytes { buffer in
                        var sent = 0
                        let base = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
                        while sent < payload.count {
                            let n = send(fd, base + sent, payload.count - sent, 0)
                            if n <= 0 { break }
                            sent += n
                        }
                    }
                }
            }
            relay?.note("toLocal")
            relay?.send(self, payload: Data(), flags: 0x10) // 纯 ACK
        }
        if tcp.isFin {
            nextClientSequence = nextClientSequence &+ 1
            relay?.send(self, payload: Data(), flags: 0x10)
            finish()
        }
    }

    // MARK: 本机 → 对端

    private func readFromLocal(_ fd: Int32) {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 8_192)
        defer { buffer.deallocate() }

        while true {
            let n = recv(fd, buffer, 8_192, 0)
            if n <= 0 { break }
            var offset = 0
            while offset < n {
                let chunk = min(1_200, n - offset)
                let data = Data(bytes: buffer + offset, count: chunk)
                relay?.note("fromLocal")
                relay?.send(self, payload: data, flags: 0x18) // PSH + ACK
                offset += chunk
            }
        }
        // 对端读完了：发 FIN，等对方也 FIN 回来再清状态。
        relay?.send(self, payload: Data(), flags: 0x11)
        state = .closing
        if socketFD >= 0 { Darwin.close(socketFD); socketFD = -1 }
    }

    func close() {
        closed = true
        if socketFD >= 0 { Darwin.close(socketFD); socketFD = -1 }
        state = .closed
        isFinished = true
    }

    private func finish() {
        close()
    }
}

// MARK: - 解析

private struct IPv4Packet {
    let source: UInt32
    let destination: UInt32
    let headerLength: UInt8
    let protocolNumber: UInt8

    init?(data: Data) {
        guard data.count >= 20 else { return nil }
        let bytes = [UInt8](data.prefix(20))
        guard bytes[0] >> 4 == 4 else { return nil }
        headerLength = bytes[0] & 0x0F
        protocolNumber = bytes[9]
        source = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
        destination = UInt32(bytes[16]) << 24 | UInt32(bytes[17]) << 16 | UInt32(bytes[18]) << 8 | UInt32(bytes[19])
    }
}

private struct TCPHeader {
    let sourcePort: UInt16
    let destinationPort: UInt16
    let sequence: UInt32
    let acknowledgment: UInt32
    let flags: UInt8
    let dataOffset: UInt8

    var isSyn: Bool { flags & 0x02 != 0 }
    var isAck: Bool { flags & 0x10 != 0 }
    var isFin: Bool { flags & 0x01 != 0 }
    var isReset: Bool { flags & 0x04 != 0 }

    init?(bytes: Data, offset: Int) {
        guard bytes.count >= offset + 20 else { return nil }
        let slice = [UInt8](bytes[offset ..< offset + 20])
        sourcePort = UInt16(slice[0]) << 8 | UInt16(slice[1])
        destinationPort = UInt16(slice[2]) << 8 | UInt16(slice[3])
        sequence = UInt32(slice[4]) << 24 | UInt32(slice[5]) << 16 | UInt32(slice[6]) << 8 | UInt32(slice[7])
        acknowledgment = UInt32(slice[8]) << 24 | UInt32(slice[9]) << 16 | UInt32(slice[10]) << 8 | UInt32(slice[11])
        dataOffset = (slice[12] >> 4)
        flags = slice[13]
    }

    func payload(in packet: Data) -> Data {
        let headerEnd = Int(dataOffset) * 4
        guard packet.count > headerEnd else { return Data() }
        return packet.subdata(in: headerEnd ..< packet.count)
    }
}

// MARK: - 组包工具

private extension Data {
    mutating func appendIPv4Header(source: UInt32, destination: UInt32,
                                   protocolNumber: UInt8, payloadLength: UInt16) {
        var header: [UInt8] = []
        header.append(0x45)                                   // version 4, IHL 5
        header.append(0x00)                                   // DSCP / ECN
        let total = UInt16(20 + Int(payloadLength))
        header.append(UInt8(total >> 8))
        header.append(UInt8(total & 0xFF))
        header.append(contentsOf: [0x00, 0x00])               // identification
        header.append(contentsOf: [0x00, 0x00])               // flags + fragment
        header.append(64)                                     // TTL
        header.append(protocolNumber)
        header.append(contentsOf: [0x00, 0x00])               // checksum 占位
        header.append(contentsOf: source.bigEndianBytes)
        header.append(contentsOf: destination.bigEndianBytes)

        let checksum = Data(header).ipChecksum()
        header[10] = UInt8(checksum >> 8)
        header[11] = UInt8(checksum & 0xFF)
        append(contentsOf: header)
    }

    mutating func appendTCP(sourcePort: UInt16, destinationPort: UInt16,
                            sequence: UInt32, acknowledgment: UInt32,
                            flags: UInt8, window: UInt16, payload: Data = Data()) {
        var header: [UInt8] = []
        header.append(contentsOf: sourcePort.bigEndianBytes)
        header.append(contentsOf: destinationPort.bigEndianBytes)
        header.append(contentsOf: sequence.bigEndianBytes)
        header.append(contentsOf: acknowledgment.bigEndianBytes)
        header.append(0x50)                                   // data offset 5
        header.append(flags)
        header.append(contentsOf: window.bigEndianBytes)
        header.append(contentsOf: [0x00, 0x00])               // checksum 占位
        header.append(contentsOf: [0x00, 0x00])               // urgent pointer
        append(contentsOf: header)
        append(payload)
    }

    func uint32(at offset: Int) -> UInt32 {
        let bytes = [UInt8](self)
        guard offset + 3 < bytes.count else { return 0 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    func ipChecksum() -> UInt16 {
        var sum: UInt32 = 0
        let bytes = [UInt8](self)
        var index = 0
        while index + 1 < bytes.count {
            sum &+= UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count { sum &+= UInt32(bytes[index]) << 8 }
        while sum > 0xFFFF { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum)
    }

    func tcpChecksum(source: UInt32, destination: UInt32, tcpOffset: Int, tcpLength: Int) -> UInt16 {
        var sum: UInt32 = 0
        sum &+= UInt32(source >> 16) & 0xFFFF
        sum &+= UInt32(source & 0xFFFF)
        sum &+= UInt32(destination >> 16) & 0xFFFF
        sum &+= UInt32(destination & 0xFFFF)
        sum &+= 6                                             // 协议号
        sum &+= UInt32(tcpLength)

        let all = [UInt8](self)
        var segment = Array(all[tcpOffset ..< tcpOffset + tcpLength])
        segment[16] = 0
        segment[17] = 0

        var index = 0
        while index + 1 < segment.count {
            sum &+= UInt32(segment[index]) << 8 | UInt32(segment[index + 1])
            index += 2
        }
        if index < segment.count { sum &+= UInt32(segment[index]) << 8 }
        while sum > 0xFFFF { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum)
    }
}

private extension UInt16 {
    var bigEndianBytes: [UInt8] { [UInt8(self >> 8), UInt8(self & 0xFF)] }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [UInt8((self >> 24) & 0xFF), UInt8((self >> 16) & 0xFF),
         UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}
