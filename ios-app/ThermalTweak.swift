import Foundation
import SwiftUI
import UIKit
import Darwin

/// 温控（实验性）：通过沙盒逃逸通道读写 launchd 的 disabled.plist，
/// 合并 com.apple.thermalmonitord=true 移除温控降频；重启后生效，关掉只删这个键还原。
/// 访问通道实现来自 hotd0g（GPL-3.0，见 Hotd0gShim.{h,m}）。
enum ThermalTweak {
    static let paths = [
        "/private/var/db/com.apple.xpc.launchd/disabled.plist",
        "/var/db/com.apple.xpc.launchd/disabled.plist",
    ]
    static let key = "com.apple.thermalmonitord"

    struct Status: Sendable {
        /// true：已写入移除温控；false：未开启；nil：状态读不到。
        var enabled: Bool?
        var detail: String
        var signing: String
    }

    enum TweakError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    enum PlistRead {
        case loaded([String: Any])
        case missing
        case unreadable(String)
    }

    // MARK: - 通道（Hotd0gShim 桥接）

    private static func dict(_ value: Any?) -> [String: Any] {
        if let d = value as? [String: Any] { return d }
        if let d = value as? NSDictionary {
            var out: [String: Any] = [:]
            for (k, v) in d { if let k = k as? String { out[k] = v } }
            return out
        }
        return [:]
    }

    private static func describe(_ result: [String: Any]) -> String {
        let stage = result["stage"] as? String ?? "?"
        let detail = result["detail"] as? String ?? "unknown"
        let code = (result["errnoValue"] as? NSNumber)?.int32Value ?? 0
        switch stage {
        case "interrupted":
            return "XPC 连接被中断（签名缺少 Siri/例外权限，或包名与证书的 App ID 不一致）"
        case "open", "read", "write":
            let err = code != 0 ? String(cString: strerror(code)) : detail
            return "\(stage)：\(err)"
        default:
            return detail.isEmpty ? stage : "\(stage)：\(detail)"
        }
    }

    private static func connectInfo() -> [String: Any] {
        dict(hd_connect())
    }

    private static func grantPath(_ path: String) throws {
        let result = dict(hd_grant_path(path))
        guard result["ok"] as? Bool == true else {
            throw TweakError.message("拿不到访问权限：\(describe(result))")
        }
    }

    static func signingSummary() -> String {
        let info = dict(hd_signing_info())
        return info["summary"] as? String ?? "unknown"
    }

    private static func readOptional(_ path: String) throws -> Data? {
        let result = dict(hd_read_file(path))
        if result["ok"] as? Bool == true { return result["data"] as? Data ?? Data() }
        if let number = result["errnoValue"] as? NSNumber, number.int32Value == ENOENT { return nil }
        throw TweakError.message(describe(result))
    }

    private static func writeInPlace(_ path: String, _ data: Data) throws {
        let result = dict(hd_write_file(path, data))
        guard result["ok"] as? Bool == true else {
            let desc = describe(result)
            if desc.contains("Operation not permitted") || desc.contains("Permission denied") {
                throw TweakError.message("写不进去：disabled.plist 属于 root，本机 App 没有修改权限（沙盒通道绕不过文件所有权）。")
            }
            throw TweakError.message("写入失败：\(desc)")
        }
    }

    private static func writeCreating(_ path: String, _ data: Data) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try grantPath(directory)
        var fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        if fd < 0 && (errno == EACCES || errno == EPERM) {
            try grantPath(directory)
            fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        }
        guard fd >= 0 else {
            let code = errno
            if code == EACCES || code == EPERM {
                throw TweakError.message("创建不了 disabled.plist：所属目录属于 root，本机 App 没有写入权限。")
            }
            throw TweakError.message("创建 disabled.plist 失败：\(String(cString: strerror(code)))")
        }
        defer { close(fd) }
        var ok = true
        data.withUnsafeBytes { raw in
            var remaining = raw.count
            var base = raw.baseAddress
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n <= 0 { ok = false; break }
                remaining -= n
                base = base?.advanced(by: n)
            }
        }
        fsync(fd)
        if !ok {
            throw TweakError.message("写入 disabled.plist 失败：\(String(cString: strerror(errno)))")
        }
    }

    // MARK: - 读写状态

    private static func readPlistResult(_ path: String) -> PlistRead {
        do {
            guard let data = try readOptional(path) else { return .missing }
            guard let any = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
                let plist = any as? [String: Any] else {
                return .unreadable("文件存在但格式无法解析")
            }
            return .loaded(plist)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    private static func thermalRead() -> (path: String, result: PlistRead) {
        var missing: (String, PlistRead)?
        var unreadable: (String, PlistRead)?
        for path in paths {
            let result = readPlistResult(path)
            switch result {
            case .loaded:
                return (path, result)
            case .missing:
                if missing == nil { missing = (path, result) }
            case .unreadable:
                if unreadable == nil { unreadable = (path, result) }
            }
        }
        return missing ?? unreadable ?? (paths[0], .missing)
    }

    static func status() -> Status {
        let signing = signingSummary()
        // 先确认通道连得上；连不上直接如实说，别把「读不到」说成「没开启」。
        let connection = connectInfo()
        if connection["ok"] as? Bool != true {
            return Status(enabled: nil, detail: "通道没连上：\(describe(connection))", signing: signing)
        }
        switch thermalRead().result {
        case .loaded(let plist):
            let on = (plist[key] as? Bool) == true
            return Status(enabled: on,
                          detail: on ? "已移除温控降频，重启后生效。重启后请回来复查。"
                                     : "当前未移除温控（系统默认调度）。",
                          signing: signing)
        case .missing:
            return Status(enabled: false, detail: "未找到 disabled.plist，当前未移除温控；开启时会新建该文件并回读校验。", signing: signing)
        case .unreadable(let reason):
            return Status(enabled: nil, detail: "读取温控配置失败：\(reason)", signing: signing)
        }
    }

    // MARK: - 写入

    private static var backupURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ThermalBackup.plist")
    }

    static func setDisabled(_ disabled: Bool) throws {
        let (path, result) = thermalRead()
        let original: [String: Any]?
        switch result {
        case .loaded(let plist): original = plist
        case .missing: original = nil
        case .unreadable(let reason):
            throw TweakError.message("disabled.plist 无法读取（\(reason)），已停止写入以免覆盖原厂配置。")
        }
        // 第一次改写前备份原文件到 App 沙盒，方便回退核对。
        if let original, !FileManager.default.fileExists(atPath: backupURL.path),
           let data = try? PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0) {
            try? data.write(to: backupURL, options: .atomic)
        }
        var dict = original ?? [:]
        if disabled { dict[key] = true } else { dict.removeValue(forKey: key) }
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        if original == nil {
            try writeCreating(path, data)
        } else {
            try writeInPlace(path, data)
        }
        // 回读校验：不一致就回滚原文件并报错。
        guard case .loaded(let readback) = readPlistResult(path) else {
            rollback(path, original)
            throw TweakError.message("写入后回读失败，已尝试回滚原文件。")
        }
        let matches: Bool = disabled ? ((readback[key] as? Bool) == true) : (readback[key] == nil)
        guard matches else {
            rollback(path, original)
            throw TweakError.message("写入后回读校验不一致，已回滚原文件。")
        }
    }

    private static func rollback(_ path: String, _ original: [String: Any]?) {
        guard let original,
              let data = try? PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0) else { return }
        try? writeInPlace(path, data)
    }

    static func diagnosticText(_ status: Status) -> String {
        var lines: [String] = []
        lines.append("FishHUD \(DeviceInfo.appVersion)")
        lines.append("温控状态: \((status.enabled == true) ? "已移除（重启生效）" : (status.enabled == false ? "未移除" : "未确认"))")
        lines.append("详情: \(status.detail)")
        lines.append("签名: \(status.signing)")
        lines.append("通道: \(dict(hd_connect())["detail"] as? String ?? "?")")
        return lines.joined(separator: "\n")
    }
}

/// 温控页：一个高风险开关 + 状态 + 回读/回滚 + 失败就能看清卡在哪。
struct ThermalSheet: View {
    let dayMode: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var status: ThermalTweak.Status?
    @State private var busy = false
    @State private var message: String?
    @State private var messageIsError = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "thermometer.sun.fill")
                                .foregroundStyle(Theme.warn)
                            Text("移除温控降频")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer(minLength: 8)
                            Toggle("", isOn: Binding(
                                get: { status?.enabled == true },
                                set: { setThermal($0) }))
                                .labelsHidden()
                                .disabled(busy || status == nil)
                        }
                        if busy {
                            Text("正在写入并回读校验…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else if let current = status {
                            Text(current.detail)
                                .font(.system(size: 12))
                                .foregroundStyle(current.enabled == nil ? Theme.warn : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("正在检测…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        if let message {
                            Text(message)
                                .font(.system(size: 12))
                                .foregroundStyle(messageIsError ? Color.red : Theme.good)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(radius: 16)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("说明")
                            .font(.system(size: 13, weight: .semibold))
                        Text("只在原 disabled.plist 字典里合并 com.apple.thermalmonitord=true，保留全部原厂键，绝不清空文件；重启后生效，重启后请回来复查开关状态，关闭只删这个键还原。\n\n警告：可能写不进（文件属 root，失败会明确报错、绝不假装成功）；长期不降频会加速电池与主板老化、可能出现过热关机，A15 及以后机型不保证完全解除限频。\n\n要求：签名自带 Siri 权限，且包名与证书的 App ID 一致；否则会卡在 XPC 连接被中断。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let signing = status?.signing {
                            Text("签名：\(signing)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(radius: 16)

                    HStack(spacing: 8) {
                        Button {
                            Haptics.light()
                            Task { await refresh() }
                        } label: {
                            smallButton("重新检测", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)

                        Button {
                            Haptics.light()
                            if let status {
                                UIPasteboard.general.string = ThermalTweak.diagnosticText(status)
                                copied = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                                    copied = false
                                }
                            }
                        } label: {
                            smallButton(copied ? "已复制" : "复制诊断",
                                        systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.plain)
                        .disabled(status == nil)
                    }
                }
                .padding(20)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("温控")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关") { dismiss() }
                }
            }
            .task { await refresh() }
        }
        .preferredColorScheme(dayMode ? .light : .dark)
    }

    private func smallButton(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .glassCard(radius: 12)
    }

    @MainActor
    private func refresh() async {
        guard !busy else { return }
        let next = await Task.detached(priority: .userInitiated) { ThermalTweak.status() }.value
        status = next
    }

    @MainActor
    private func setThermal(_ on: Bool) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            let outcome: (String, Bool, ThermalTweak.Status) = await Task.detached(priority: .userInitiated) {
                var resultMessage = ""
                var isError = false
                do {
                    if on {
                        // 先读一次：状态读不到就别写入（失败明确报出来）
                        let before = ThermalTweak.status()
                        if before.enabled == nil {
                            throw ThermalTweak.TweakError.message("当前状态读不到，先不写入：\(before.detail)")
                        }
                    }
                    try ThermalTweak.setDisabled(on)
                    resultMessage = on
                        ? "移除温控已写入并回读校验通过，重启后生效，请重启后回来复查。"
                        : "温控已还原（键已删除）并回读校验通过，重启后生效。"
                } catch {
                    isError = true
                    resultMessage = "操作失败：\(error.localizedDescription)"
                }
                return (resultMessage, isError, ThermalTweak.status())
            }.value
            busy = false
            message = outcome.0
            messageIsError = outcome.1
            status = outcome.2
        }
    }
}
