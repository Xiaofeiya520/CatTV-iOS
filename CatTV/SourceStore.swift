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

    var cmsSources: [MediaSource] { sources.filter { $0.type == .cms } }
    var liveSources: [MediaSource] { sources.filter { $0.type == .live } }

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

    func delete(_ source: MediaSource) {
        sources.removeAll { $0.id == source.id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
