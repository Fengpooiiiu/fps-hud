import Foundation
import SwiftUI

/// 一次成功的启动记录。
struct LaunchRecord: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var date: Date
    var seconds: Double
}

/// 最近几次启动，落在 UserDefaults 里，退出 App 也在。
final class LaunchHistoryStore: ObservableObject {
    static let shared = LaunchHistoryStore()

    /// 只留最近三次：再多也记不住，列表还占地方。
    static let limit = 3
    private static let key = "launchHistory.v1"

    @Published private(set) var records: [LaunchRecord] = []

    private init() { reload() }

    private func reload() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let decoded = try? JSONDecoder().decode([LaunchRecord].self, from: data) else {
            records = []
            return
        }
        records = Array(decoded.prefix(Self.limit))
    }

    func record(name: String, seconds: Double, at date: Date = Date()) {
        var next = records
        next.insert(LaunchRecord(name: name, date: date, seconds: seconds), at: 0)
        records = Array(next.prefix(Self.limit))
        persist()
    }

    func clear() {
        records = []
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    /// 「3 分钟前」这种能一眼看懂的相对时间。
    static func relative(from date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "刚刚"
        case ..<3600: return "\(Int(seconds / 60)) 分钟前"
        case ..<86400: return "\(Int(seconds / 3600)) 小时前"
        default: return "\(Int(seconds / 86400)) 天前"
        }
    }
}

/// 最近三次启动的小卡片。
struct LaunchHistoryCard: View {
    @ObservedObject private var store = LaunchHistoryStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("最近启动")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                if !store.records.isEmpty {
                    Text("\(store.records.count)/\(LaunchHistoryStore.limit)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if store.records.isEmpty {
                Text("还没有启动过。点上面的按钮，带面板进一次游戏，这里会留下记录。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.records) { record in
                    HStack(spacing: 8) {
                        Text(record.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(LaunchHistoryStore.relative(from: record.date))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1fs", record.seconds))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassCard(radius: 16)
    }
}
