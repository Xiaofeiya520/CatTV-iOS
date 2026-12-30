import Foundation

final class HistoryStore: ObservableObject {
    @Published var records: [WatchRecord] = [] {
        didSet { save() }
    }

    private let key = "cattv.history.v1"

    /// 同一影视唯一键：只按片名（去空格/大小写），换线路/换源/换集都算同一部
    static func titleKey(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatchRecord].self, from: data) {
            // 清理旧版本换线路/换源产生的重复记录，每部只留最近一条
            var seen = Set<String>()
            records = decoded.sorted { $0.updatedAt > $1.updatedAt }.filter {
                seen.insert(Self.titleKey($0.name)).inserted
            }
        }
    }

    func upsert(_ record: WatchRecord) {
        var updated = record
        updated.updatedAt = Date()
        let key = Self.titleKey(updated.name)
        records.removeAll { $0.id == updated.id || Self.titleKey($0.name) == key }
        records.insert(updated, at: 0)
        if records.count > 60 { records = Array(records.prefix(60)) }
    }

    func updateProgress(id: String, position: Double, duration: Double) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].position = position
        if duration > 0 { records[index].duration = duration }
        records[index].updatedAt = Date()
        let record = records.remove(at: index)
        // 进度回调也顺手清掉同片名的旧重复，只留一个
        let key = Self.titleKey(record.name)
        records.removeAll { Self.titleKey($0.name) == key }
        records.insert(record, at: 0)
    }

    func remove(_ record: WatchRecord) {
        let key = Self.titleKey(record.name)
        records.removeAll { $0.id == record.id || Self.titleKey($0.name) == key }
    }

    func clear() {
        records = []
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
