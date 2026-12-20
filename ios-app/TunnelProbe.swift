import Foundation
import NetworkExtension
import SwiftUI

/// 内嵌隧道：打开 App 就自动连上，给启动流程用。
///
/// 扩展里不实现 TCP，只做地址镜像（做法取自 LocalDevVPN）：
/// 隧道里只放 10.7.0.1/32，设备地址 10.7.1.1，收到的包把源/目的 IP 对调写回去，
/// 剩下的握手、序列号、重传全交给系统的 TCP 栈。
///
/// 免费证书签的包没有 Network Extension 权限，内嵌隧道起不来；这时可以走
/// WireGuard 那条：App 把一条 WireGuard 配置交给 WireGuard App 导入并打开，
/// Rust 那边在 127.0.0.1:51821 当对端做同样的地址镜像。
@MainActor
final class TunnelProbe: ObservableObject {

    static let shared = TunnelProbe()

    enum Phase: Equatable {
        case idle
        case preparing
        case running
        case failed(String)
        /// 没有内置隧道权限、WireGuard 隧道又没开：显示 WireGuard 引导卡。
        case needsWireGuard
    }

    /// 隧道方式：自动（有权限用内置，没有用 WireGuard）/ 内置 / WireGuard。
    enum TunnelMode: String, CaseIterable, Equatable {
        case auto
        case bundled
        case wireguard

        var title: String {
            switch self {
            case .auto: return "自动"
            case .bundled: return "内置隧道"
            case .wireguard: return "WireGuard"
            }
        }
    }

    /// 一次失败的原因：短标题给状态灯，详细说明给用户看，raw 留给「复制诊断」。
    struct Failure: Equatable {
        enum Kind: String {
            case missingEntitlement = "missing-entitlement"
            case missingExtension = "missing-extension"
            case notAllowed = "not-allowed"
            case notStarted = "not-started"
            case timeout = "timeout"
            case other = "other"
        }

        let kind: Kind
        let title: String
        let detail: String
        let raw: String
    }

    /// 描述文件里能不能看到 Network Extension 权限。读不到描述文件时是 unknown，
    /// 不是「没有」——unknown 不能拿来拦人。
    enum EntitlementCheck: String, Equatable {
        case granted = "有"
        case missing = "无"
        case unknown = "未知"
    }

    static let modeDefaultsKey = "tunnelMode"

    /// 扩展 bundle id 的兜底值。实际用 `resolvedProviderBundleId`，因为全能签
    /// 重签名有可能改写 bundle id，写死的话会指到一条根本不存在的扩展。
    static let fallbackProviderBundleId = "com.fishhud.hud.tunnel"

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var failure: Failure?
    @Published private(set) var detail: String = "还没连过"
    @Published private(set) var address: String?
    @Published var mode: TunnelMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeDefaultsKey)
        }
    }

    private var manager: NETunnelProviderManager?
    private var rawError: String = "—"
    private var loopbackError: String = ""

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.modeDefaultsKey) ?? ""
        mode = TunnelMode(rawValue: raw) ?? .auto
    }

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    /// 自动：缺 Network Extension 权限走 WireGuard，其余走内置隧道。
    var effectiveMode: TunnelMode {
        switch mode {
        case .auto:
            return Self.lacksNetworkExtension ? .wireguard : .bundled
        case .bundled, .wireguard:
            return mode
        }
    }

    static var lacksNetworkExtension: Bool {
        appEntitlement == .missing || extensionEntitlement == .missing
    }

    /// WireGuard 那条隧道开没开：utun 上有 10.7.x 的地址就是开着。
    static var wireGuardTunnelAddress: String? {
        guard let address = NetworkStatus.vpnState().tunnelAddress,
              address.hasPrefix("10.7.") else { return nil }
        return address
    }

    // MARK: - 签名自检

    /// 包里那个 appex。重签名时扩展要是没签进去，就找不到。
    static var bundledAppexURL: URL? {
        guard let url = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil) else { return nil }
        return items.first { $0.pathExtension == "appex" }
    }

    /// 安装后的 appex 真实 CFBundleIdentifier，读不到才退回硬编码。
    static var resolvedProviderBundleId: String {
        if let appex = bundledAppexURL,
           let info = Bundle(url: appex),
           let id = info.bundleIdentifier {
            return id
        }
        return fallbackProviderBundleId
    }

    /// 重签名后的包里有 embedded.mobileprovision，里面嵌着一段 XML plist，
    /// 截出来解析就能看到这次签名给的 Entitlements。
    private static func profileEntitlements(in bundle: Bundle) -> [String: Any]? {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound else { return nil }
        let slice = data[start.lowerBound..<end.upperBound]
        guard let parsed = try? PropertyListSerialization.propertyList(
            from: Data(slice), options: [], format: nil),
              let plist = parsed as? [String: Any] else { return nil }
        return plist["Entitlements"] as? [String: Any]
    }

    private static func grantPacketTunnel(_ entitlements: [String: Any]) -> Bool {
        let key = "com.apple.developer.networking.networkextension"
        if let list = entitlements[key] as? [String] {
            return list.contains { $0.hasPrefix("packet-tunnel-provider") }
        }
        if let text = entitlements[key] as? String {
            return text.contains("packet-tunnel-provider")
        }
        return false
    }

    private static func entitlementCheck(in bundle: Bundle) -> EntitlementCheck {
        guard let ents = profileEntitlements(in: bundle) else { return .unknown }
        return grantPacketTunnel(ents) ? .granted : .missing
    }

    // MARK: - 代码签名里的 entitlements

    /// 从可执行文件的代码签名里读 entitlements。
    ///
    /// 描述文件（embedded.mobileprovision）里写着有权限，不代表实际签进程序的
    /// entitlements 还有——有的签名工具只动签名那一层，描述文件原样留在包里。
    /// 这里走 Mach-O 的 LC_CODE_SIGNATURE → 超级块 → type 5（XML entitlements）。
    static func codeSignEntitlements(of executable: URL?) -> [String: Any]? {
        guard let executable,
              let data = try? Data(contentsOf: executable),
              data.count >= 32 else { return nil }

        func u32le(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        func u32be(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            return data.withUnsafeBytes {
                UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }

        guard u32le(0) == 0xFEEDFACF, let ncmds = u32le(16) else { return nil }
        var offset = 32
        var sigOffset: Int?
        for _ in 0..<min(Int(ncmds), 1024) {
            guard let cmd = u32le(offset), let cmdsize = u32le(offset + 4), cmdsize >= 8 else { return nil }
            if cmd == 0x1D {
                if let dataoff = u32le(offset + 8) { sigOffset = Int(dataoff) }
                break
            }
            offset += Int(cmdsize)
        }
        guard let sigOffset, sigOffset + 12 <= data.count, u32be(sigOffset) == 0xFADE0CC0,
              let count = u32be(sigOffset + 8) else { return nil }

        for index in 0..<min(Int(count), 64) {
            let entry = sigOffset + 12 + index * 8
            guard let type = u32be(entry), let blobOffset = u32be(entry + 4) else { continue }
            guard type == 5 else { continue }
            let base = sigOffset + Int(blobOffset)
            guard base + 8 <= data.count, u32be(base) == 0xFADE7171,
                  let length = u32be(base + 4) else { continue }
            let start = base + 8
            let end = min(base + Int(length), data.count)
            guard end > start else { continue }
            var xml = data.subdata(in: start..<end)
            while let last = xml.last, last == 0 { xml.removeLast() }
            guard let parsed = try? PropertyListSerialization.propertyList(from: xml, options: [], format: nil),
                  let dict = parsed as? [String: Any] else { continue }
            return dict
        }
        return nil
    }

    private static func codeSignEntitlementCheck(executable: URL?) -> EntitlementCheck {
        guard let ents = codeSignEntitlements(of: executable) else { return .unknown }
        return grantPacketTunnel(ents) ? .granted : .missing
    }

    /// 代码签名里的 Network Extension 权限（真正决定系统让不让开 VPN 的那份）。
    static var appEntitlement: EntitlementCheck {
        let check = codeSignEntitlementCheck(executable: Bundle.main.executableURL)
        if check != .unknown { return check }
        return entitlementCheck(in: Bundle.main)
    }

    static var extensionEntitlement: EntitlementCheck {
        guard let appex = bundledAppexURL, let ext = Bundle(url: appex) else { return .unknown }
        let check = codeSignEntitlementCheck(executable: ext.executableURL)
        if check != .unknown { return check }
        return entitlementCheck(in: ext)
    }

    /// 描述文件里的权限（诊断里跟代码签名对照用）。
    static var appProfileEntitlement: EntitlementCheck {
        entitlementCheck(in: Bundle.main)
    }

    static var extensionProfileEntitlement: EntitlementCheck {
        guard let appex = bundledAppexURL, let ext = Bundle(url: appex) else { return .unknown }
        return entitlementCheck(in: ext)
    }

    /// 建 VPN 配置之前先查两样一定会让打开失败的东西：
    /// 包里有没有 appex、描述文件里有没有 Network Extension 权限。
    private static func preflightFailure() -> Failure? {
        guard bundledAppexURL != nil else {
            return missingExtensionFailure(raw: "appex missing")
        }
        if appEntitlement == .missing || extensionEntitlement == .missing {
            return missingEntitlementFailure(
                raw: "app=\(appEntitlement.rawValue) ext=\(extensionEntitlement.rawValue)")
        }
        return nil
    }

    // MARK: - 失败说明

    private static func missingEntitlementFailure(raw: String) -> Failure {
        Failure(
            kind: .missingEntitlement,
            title: "缺 VPN 权限",
            detail: "隧道开不了：这个安装包的签名没有 VPN 隧道权限（Network Extension）。自己用普通证书或免费 Apple ID 签的包，多半都是这个原因，去设置里删 VPN 配置也没用。\n解决：用带 Network Extension（packet-tunnel-provider）权限的描述文件重新签名，主 App 和 FishHUDTunnel 扩展都要签上；或者把隧道方式改成 WireGuard。",
            raw: raw)
    }

    private static func missingExtensionFailure(raw: String) -> Failure {
        Failure(
            kind: .missingExtension,
            title: "缺隧道扩展",
            detail: "隧道开不了：安装包里没有 FishHUDTunnel 扩展，或者扩展没签上名。\n解决：重新签名时把扩展一起签上，并用扩展对应的 App ID / 描述文件；删 VPN 配置解决不了这个问题。",
            raw: raw)
    }

    private static func notStartedFailure(raw: String) -> Failure {
        Failure(
            kind: .notStarted,
            title: "没起来",
            detail: "VPN 配置建好了，但隧道没启动起来。\n先试：设置 → 通用 → VPN 与设备管理 → 删掉 FishHUD 那条 → 回 FishHUD 点隧道状态重试。\n还不行，多半是签名缺 VPN 权限或扩展没签好，需要重新签名。",
            raw: raw)
    }

    private static func timeoutFailure(raw: String) -> Failure {
        Failure(
            kind: .timeout,
            title: "连接超时",
            detail: "20 秒内没连上。\n先试：设置 → 通用 → VPN 与设备管理 → 删掉 FishHUD 那条 → 回 FishHUD 点隧道状态重试。\n还不行，多半是签名缺 VPN 权限或扩展没签好，需要重新签名。",
            raw: raw)
    }

    private static func failure(for error: Error) -> Failure {
        let ns = error as NSError
        let raw = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"

        // 签名缺权限时，saveToPreferences 常报 NEVPNErrorDomain 1 或 POSIX EPERM，先按自检归类。
        if appEntitlement == .missing || extensionEntitlement == .missing {
            return missingEntitlementFailure(raw: raw)
        }
        if bundledAppexURL == nil {
            return missingExtensionFailure(raw: raw)
        }
        if ns.domain == "NEVPNErrorDomain" {
            switch ns.code {
            case 1, 4:
                return Failure(
                    kind: .notAllowed,
                    title: "没被允许",
                    detail: "系统没有允许添加 VPN 配置（第一次弹出“添加 VPN 配置”时点了不允许）。\n处理：去 设置 → 通用 → VPN 与设备管理 看有没有 FishHUD 的配置，有就删掉，再回 FishHUD 点隧道状态重试。\n要是从来没弹过那个提示，多半是签名缺 VPN 权限，需要换带权限的描述文件重签。",
                    raw: raw)
            case 2, 3:
                return notStartedFailure(raw: raw)
            case 5:
                return Failure(
                    kind: .notAllowed,
                    title: "连接失败",
                    detail: "系统没允许保存 VPN 配置（NEVPNErrorDomain 5）。\n多半是签名缺 Network Extension 权限，或者 FishHUDTunnel 扩展没签好；\n要是以前留下的旧配置，去 设置 → 通用 → VPN 与设备管理 删掉 FishHUD 那条再试。",
                    raw: raw)
            default:
                break
            }
        }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == 1 || ns.code == 13) {
            return missingEntitlementFailure(raw: raw)
        }
        return Failure(
            kind: .other,
            title: "连接失败",
            detail: "连不上（错误：\(ns.domain) \(ns.code)）。点『复制诊断』把信息发给开发者。",
            raw: raw)
    }

    private func fail(_ failure: Failure) {
        self.failure = failure
        self.detail = failure.title
        self.rawError = failure.raw
        self.phase = .failed(failure.title)
    }

    // MARK: - 状态

    /// 打开 App 时调用：已经连着就沿用，没连就自己连上。
    func autoStart() async {
        await refresh()
        if isRunning { return }
        await start()
    }

    func refresh() async {
        if effectiveMode == .wireguard {
            refreshWireGuard()
            return
        }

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
            failure = nil
            rawError = "—"
            detail = "地址镜像 \(address ?? "10.7.1.1")"
        case .connecting, .reasserting:
            phase = .preparing
            detail = "正在连接"
        case .disconnecting:
            phase = .preparing
            detail = "正在断开"
        case .invalid:
            // 配置被从 设置 → VPN 与设备管理 里删掉了，下次重新建一条。
            self.manager = nil
            phase = .idle
            detail = "还没有隧道配置"
        default:
            phase = .idle
            detail = address.map { "还没连 · \($0)" } ?? "还没连"
        }
    }

    /// WireGuard 模式下的状态：对端在跑没跑、WireGuard 隧道开没开。
    private func refreshWireGuard() {
        if let error = Bridge.loopbackStart() {
            loopbackError = error
        } else {
            loopbackError = ""
        }

        if let wgAddress = Self.wireGuardTunnelAddress {
            phase = .running
            failure = nil
            rawError = "—"
            address = wgAddress
            detail = "地址镜像 \(wgAddress)"
        } else {
            failure = nil
            phase = .needsWireGuard
            detail = "用 WireGuard 连"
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
        failure = nil
        rawError = "—"
        detail = "正在检查签名"

        // 隧道方式：WireGuard（或自动且缺权限）走 WireGuard 那条路。
        if effectiveMode == .wireguard {
            refreshWireGuard()
            return
        }

        if let pre = Self.preflightFailure() {
            fail(pre)
            return
        }

        do {
            detail = "正在写入 VPN 配置"
            let mgr = try await findOrMakeManager()
            mgr.isEnabled = true
            try await mgr.saveToPreferences()
            try await mgr.loadFromPreferences()

            guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else {
                fail(Failure(
                    kind: .other,
                    title: "连接失败",
                    detail: "连不上（配置类型不对，不是 Packet Tunnel）。点『复制诊断』把信息发给开发者。",
                    raw: "protocol is not NETunnelProviderProtocol"))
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
                    failure = nil
                    rawError = "—"
                    address = NetworkStatus.vpnState().tunnelAddress
                    detail = "地址镜像 \(address ?? "10.7.1.1")"
                    return
                }
                if status == .disconnected,
                   sawConnecting || Date().timeIntervalSince(startedAt) > 3 {
                    fail(Self.notStartedFailure(raw: "status disconnected"))
                    return
                }
            }

            fail(Self.timeoutFailure(raw: "20s timeout"))
        } catch {
            fail(Self.failure(for: error))
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        phase = .idle
        failure = nil
        detail = "已停止"
        address = nil
    }

    // MARK: - 诊断

    /// 「复制诊断」复制出去的文本：别人失败时把它发回来就能定位。
    var diagnosticsText: String {
        let appex = Self.bundledAppexURL != nil ? "有" : "无"
        let ent = "主 App \(Self.appEntitlement.rawValue)、扩展 \(Self.extensionEntitlement.rawValue)"
        let stage: String
        if isRunning {
            stage = "running"
        } else if failure != nil {
            stage = "failed"
        } else if phase == .preparing {
            stage = "preparing"
        } else if phase == .needsWireGuard {
            stage = "needs-wireguard"
        } else {
            stage = "idle"
        }
        let wgAddress = Self.wireGuardTunnelAddress ?? "—"
        return """
        FishHUD \(DeviceInfo.appVersion)
        机型: \(DeviceInfo.machine) · 系统: iPadOS \(DeviceInfo.systemVersion)
        隧道方式: \(mode.title)（生效：\(effectiveMode.title)）
        WireGuard 隧道地址: \(wgAddress)
        本地对端: \(loopbackError.isEmpty ? "正常" : loopbackError)
        隧道扩展: \(Self.resolvedProviderBundleId)（包内：\(appex)）
        NE 权限: \(ent)（packet-tunnel-provider）
        阶段: \(stage)
        错误: \(failure?.raw ?? rawError)
        说明: \(failure?.detail ?? detail)
        """
    }
}
