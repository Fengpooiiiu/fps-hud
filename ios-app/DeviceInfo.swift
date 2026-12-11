import Foundation
import UIKit

/// 设备与系统信息，给主界面的铭牌用。全部是真读出来的值，读不到就显示 —。
enum DeviceInfo {

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "—" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "—" }
        return String(cString: buffer)
    }

    /// hw.machine，例如 iPad14,3。
    static var machine: String { sysctlString("hw.machine") }

    /// 把代号翻成人话，翻不到就原样给。
    static var modelName: String {
        let raw = machine
        return friendlyModels[raw] ?? raw
    }

    private static let friendlyModels: [String: String] = [
        "iPad13,18": "iPad (第 10 代)",
        "iPad13,19": "iPad (第 10 代)",
        "iPad14,3": "iPad Pro 11″ (M2)",
        "iPad14,4": "iPad Pro 11″ (M2)",
        "iPad14,5": "iPad Pro 12.9″ (M2)",
        "iPad14,6": "iPad Pro 12.9″ (M2)",
        "iPad14,8": "iPad Air 11″ (M2)",
        "iPad14,9": "iPad Air 11″ (M2)",
        "iPad14,10": "iPad Air 13″ (M2)",
        "iPad14,11": "iPad Air 13″ (M2)",
        "iPad16,3": "iPad Pro 11″ (M4)",
        "iPad16,4": "iPad Pro 11″ (M4)",
        "iPad16,5": "iPad Pro 13″ (M4)",
        "iPad16,6": "iPad Pro 13″ (M4)",
        "iPad17,1": "iPad Pro 11″ (M5)",
        "iPad17,2": "iPad Pro 11″ (M5)",
        "iPad17,3": "iPad Pro 13″ (M5)",
        "iPad17,4": "iPad Pro 13″ (M5)",
    ]

    static var systemVersion: String { UIDevice.current.systemVersion }

    /// kern.osrelease，Darwin 版本。
    static var darwin: String { sysctlString("kern.osrelease") }

    static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    /// 屏幕像素分辨率，例如 2388×1668。
    static var screenResolution: String {
        let bounds = UIScreen.main.nativeBounds
        guard bounds.width > 0, bounds.height > 0 else { return "—" }
        return "\(Int(bounds.width))×\(Int(bounds.height))"
    }
}
