import SwiftUI

@main
struct CatTVNativeApp: App {
    @StateObject private var store = SourceStore()
    @StateObject private var history = HistoryStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(history)
        }
    }
}

/// 继续观看记录（二期完善收藏/历史页，一期先存进度供首页占位展示）
final class HistoryStore: ObservableObject {
    @Published var records: [WatchRecord] = [] { didSet { save() } }
    private let key = "cattvnative.history.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatchRecord].self, from: data) {
            records = decoded
        }
    }
    func upsert(_ record: WatchRecord) {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        if records.count > 100 { records = Array(records.prefix(100)) }
    }
    func clear() { records = [] }
    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.47, green: 0.83, blue: 0.63)
}

extension View {
    /// 液态玻璃小按钮底（iPhone 用半透明实色省性能，iPad 真模糊）
    func glass(cornerRadius: CGFloat = 18) -> some View {
        background(
            Group {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.white.opacity(0.14))
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(.ultraThinMaterial)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.white.opacity(0.25), lineWidth: 0.5))
        )
    }
}
