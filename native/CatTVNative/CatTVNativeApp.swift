import SwiftUI

@main
struct CatTVNativeApp: App {
    @StateObject private var store = SourceStore()
    @StateObject private var history = HistoryStore()
    @StateObject private var favorites = FavoriteStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(history)
                .environmentObject(favorites)
                .accentColor(Theme.accent)
        }
    }
}

/// 继续观看记录：UserDefaults 持久化（cattvnative. 前缀）
final class HistoryStore: ObservableObject {
    @Published var records: [WatchRecord] = [] { didSet { save() } }
    private let key = "cattvnative.history.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatchRecord].self, from: data) {
            records = decoded.sorted { $0.updatedAt > $1.updatedAt }
        }
    }
    func upsert(_ record: WatchRecord) {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        if records.count > 100 { records = Array(records.prefix(100)) }
    }
    func remove(_ record: WatchRecord) { records.removeAll { $0.id == record.id } }
    func clear() { records = [] }
    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// 设计 tokens（clean-room：仅参考深色影院风的色值/圆角/间距数值，代码自写）
enum Theme {
    private static func dyn(_ lr: Double, _ lg: Double, _ lb: Double,
                            _ dr: Double, _ dg: Double, _ db: Double,
                            la: Double = 1, da: Double = 1) -> Color {
        Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: dr, green: dg, blue: db, alpha: da)
                : UIColor(red: lr, green: lg, blue: lb, alpha: la)
        })
    }
    static let background = dyn(0.949,0.949,0.969, 0.043,0.047,0.063)
    static let card = dyn(1,1,1, 0.086,0.094,0.125)
    static let cardElevated = dyn(0.980,0.982,0.992, 0.118,0.129,0.169)
    static let accent = dyn(0,0.443,0.890, 0.369,0.659,1)
    static let ratingGold = dyn(0.788,0.525,0.043, 0.976,0.769,0.278)
    static let primaryFill = dyn(0.078,0.082,0.106, 0.988,0.988,0.996)
    static let primaryForeground = dyn(1,1,1, 0.043,0.047,0.063)
    static let textPrimary = dyn(0.071,0.075,0.094, 0.961,0.965,0.980)
    static let textSecondary = dyn(0.110,0.114,0.137, 0.922,0.933,0.973, la: 0.62, da: 0.64)
    static let textTertiary = dyn(0.110,0.114,0.137, 0.922,0.933,0.973, la: 0.50, da: 0.50)
    static let separator = dyn(0.235,0.235,0.263, 1,1,1, la: 0.14, da: 0.12)
    static let stroke = dyn(0,0,0, 1,1,1, la: 0.07, da: 0.11)
    static let subtleFill = dyn(0.463,0.463,0.502, 1,1,1, la: 0.10, da: 0.08)

    static let radiusPoster: CGFloat = 12
    static let radiusCard: CGFloat = 16
    static let radiusHero: CGFloat = 20
    static let spacingXS: CGFloat = 8
    static let spacingSM: CGFloat = 12
    static let spacingMD: CGFloat = 16
    static let spacingLG: CGFloat = 20
    static let spacingXL: CGFloat = 28
}

extension View {
    /// 液态玻璃小按钮底（iPhone 用半透明实色省性能，iPad 真模糊）
    func glass(cornerRadius: CGFloat = 18) -> some View {
        background(
            Group {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Theme.subtleFill)
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 0.5))
        )
    }

    /// 卡片底
    func cardBackground(cornerRadius: CGFloat = Theme.radiusCard) -> some View {
        background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Theme.card)
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Theme.separator, lineWidth: 0.5))
        )
    }
}
