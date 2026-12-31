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
                .preferredColorScheme(.dark)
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
    static let background = Color(red: 0.043, green: 0.047, blue: 0.063)
    static let card = Color(red: 0.086, green: 0.094, blue: 0.125)
    static let cardElevated = Color(red: 0.118, green: 0.129, blue: 0.169)
    static let accent = Color(red: 0.369, green: 0.659, blue: 1.000)
    static let textPrimary = Color(red: 0.961, green: 0.965, blue: 0.980)
    static let textSecondary = Color(red: 0.922, green: 0.933, blue: 0.973).opacity(0.64)
    static let textTertiary = Color(red: 0.922, green: 0.933, blue: 0.973).opacity(0.50)
    static let separator = Color.white.opacity(0.08)
    static let stroke = Color.white.opacity(0.12)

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
                        .fill(Color.white.opacity(0.10))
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
