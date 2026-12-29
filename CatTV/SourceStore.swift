import Foundation

final class SourceStore: ObservableObject {
    @Published var sources: [MediaSource] = [] {
        didSet { save() }
    }

    private let key = "cattv.sources.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([MediaSource].self, from: data) {
            sources = decoded
        }
    }

    var cmsSources: [MediaSource] { sources.filter { $0.type == .cms && $0.enabled } }
    var allCMSSources: [MediaSource] { sources.filter { $0.type == .cms } }
    var danmakuSources: [MediaSource] { sources.filter { $0.type == .danmaku && $0.enabled } }
    var liveSources: [MediaSource] { sources.filter { $0.type == .live && $0.enabled } }
    var allLiveSources: [MediaSource] { sources.filter { $0.type == .live } }
    var allDanmakuSources: [MediaSource] { sources.filter { $0.type == .danmaku } }

    func add(name: String, url: String, type: SourceType) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        sources.append(MediaSource(name: trimmedName.isEmpty ? "未命名源" : trimmedName,
                                   url: trimmedURL, type: type))
    }

    @discardableResult
    func addImported(_ newSources: [MediaSource]) -> Int {
        var added = 0
        for src in newSources where !sources.contains(where: { $0.url == src.url && $0.type == src.type }) {
            sources.append(src); added += 1
        }
        return added
    }

    func delete(at offsets: IndexSet) {
        sources.remove(atOffsets: offsets)
    }

    func update(_ source: MediaSource) {
        if let i = sources.firstIndex(where: { $0.id == source.id }) { sources[i] = source }
    }

    func setEnabled(_ source: MediaSource, _ enabled: Bool) {
        if let i = sources.firstIndex(where: { $0.id == source.id }) { sources[i].enabled = enabled }
    }

    func delete(_ source: MediaSource) {
        sources.removeAll { $0.id == source.id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

final class FavoriteStore: ObservableObject {
    @Published var items: [FavoriteItem] = [] { didSet { save() } }
    private let key = "cattv.favorites.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([FavoriteItem].self, from: data) {
            items = decoded.sorted { $0.addedAt > $1.addedAt }
        }
    }
    func contains(id: String) -> Bool { items.contains { $0.id == id } }
    func toggle(_ item: FavoriteItem) {
        if contains(id: item.id) { items.removeAll { $0.id == item.id } }
        else { items.insert(item, at: 0) }
    }
    func remove(_ item: FavoriteItem) { items.removeAll { $0.id == item.id } }
    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
