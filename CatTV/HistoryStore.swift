import Foundation

final class HistoryStore: ObservableObject {
    @Published var records: [WatchRecord] = [] {
        didSet { save() }
    }

    private let key = "cattv.history.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatchRecord].self, from: data) {
            records = decoded.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    func upsert(_ record: WatchRecord) {
        var updated = record
        updated.updatedAt = Date()
        records.removeAll { $0.id == updated.id }
        records.insert(updated, at: 0)
        if records.count > 60 { records = Array(records.prefix(60)) }
    }

    func updateProgress(id: String, position: Double, duration: Double) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].position = position
        if duration > 0 { records[index].duration = duration }
        records[index].updatedAt = Date()
        let record = records.remove(at: index)
        records.insert(record, at: 0)
    }

    func remove(_ record: WatchRecord) {
        records.removeAll { $0.id == record.id }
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
