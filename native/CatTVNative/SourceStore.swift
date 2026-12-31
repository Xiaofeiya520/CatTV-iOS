// 源存储复用自 CatTV-iOS。
import SwiftUI

final class SourceStore: ObservableObject {
    @Published var sources: [MediaSource] = [] {
        didSet { save() }
    }
    @Published var subscriptions: [SourceSubscription] = [] {
        didSet { saveSubscriptions() }
    }
    /// 当前选中点播源，持久化，切页/回前台/重启都恢复，不再重置
    @Published var selectedCMSID: UUID? {
        didSet { UserDefaults.standard.set(selectedCMSID?.uuidString, forKey: "cattvnative.selectedCMSID") }
    }
    @Published var selectedLiveID: UUID? {
        didSet { UserDefaults.standard.set(selectedLiveID?.uuidString, forKey: "cattvnative.selectedLiveID") }
    }
    /// 设定全部源：开启后全部启用的点播源都选取使用，选取锁定不可取消；
    /// 关闭后恢复手动选取（保留当时的全部选取，可再自行取消）
    @Published var sourceLocked: Bool {
        didSet {
            UserDefaults.standard.set(sourceLocked, forKey: "cattvnative.sourceLocked")
            if sourceLocked { applyAllCMSSources() }
        }
    }
    @Published var refreshingSubscriptions: Set<UUID> = []
    /// 多源拉取：可同时选取好几个源，主页并行拉取合并
    @Published var selectedCMSIDs: Set<UUID> = [] {
        didSet { UserDefaults.standard.set(selectedCMSIDs.map { $0.uuidString }.joined(separator: ","), forKey: "cattvnative.selectedCMSIDs") }
    }

    private let key = "cattvnative.sources.v1"
    private let subKey = "cattvnative.subscriptions.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([MediaSource].self, from: data) {
            sources = decoded
        }
        if let data = UserDefaults.standard.data(forKey: subKey),
           let decoded = try? JSONDecoder().decode([SourceSubscription].self, from: data) {
            subscriptions = decoded
        }
        if let raw = UserDefaults.standard.string(forKey: "cattvnative.selectedCMSID") {
            selectedCMSID = UUID(uuidString: raw)
        }
        if let raw = UserDefaults.standard.string(forKey: "cattvnative.selectedLiveID") {
            selectedLiveID = UUID(uuidString: raw)
        }
        sourceLocked = UserDefaults.standard.bool(forKey: "cattvnative.sourceLocked")
        if let raw = UserDefaults.standard.string(forKey: "cattvnative.selectedCMSIDs") {
            // 键存在即尊重用户选取，包括「取消全部」后的空选
            selectedCMSIDs = Set(raw.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
        } else if let id = selectedCMSID {
            selectedCMSIDs = [id]
        }
        purgeRemovedBuiltin()
        // 旧版「锁定当前源」开启状态升级后按新语义处理：全部源都选取
        if sourceLocked { applyAllCMSSources() }
    }

    /// 设定全部源：把全部启用的点播源都设为已选取
    func applyAllCMSSources() {
        let all = cmsSources
        selectedCMSIDs = Set(all.map { $0.id })
        if let id = selectedCMSID, all.contains(where: { $0.id == id }) {
            // 当前源保留，只补齐全部选取
        } else {
            selectedCMSID = all.first?.id
        }
    }

    /// 内置源已删除：清理之前自动添加的爱看/懂片帝/厂长资源，不再自动添加
    private func purgeRemovedBuiltin() {
        UserDefaults.standard.removeObject(forKey: "cattvnative.builtinSeeded.v22")
        let removedIDs = Set(sources.filter { $0.url.hasPrefix("drpy://") }.map { $0.id })
        guard !removedIDs.isEmpty else { return }
        sources.removeAll { removedIDs.contains($0.id) }
        selectedCMSIDs.subtract(removedIDs)
        if let id = selectedCMSID, removedIDs.contains(id) {
            selectedCMSID = sources.first(where: { $0.type == .cms })?.id
        }
        // 清理内置源把选取清空时，自动选取剩下的第一个点播源，
        // 不然首页会停在「还没有选取源」
        if selectedCMSIDs.isEmpty, let first = cmsSources.first {
            selectedCMSIDs = [first.id]
            selectedCMSID = first.id
        }
    }

    var cmsSources: [MediaSource] { sources.filter { $0.type == .cms && $0.enabled && !$0.stale } }
    var allCMSSources: [MediaSource] { sources.filter { $0.type == .cms } }
    var danmakuSources: [MediaSource] { sources.filter { $0.type == .danmaku && $0.enabled && !$0.stale } }
    var liveSources: [MediaSource] { sources.filter { $0.type == .live && $0.enabled && !$0.stale } }
    var allLiveSources: [MediaSource] { sources.filter { $0.type == .live } }
    var allDanmakuSources: [MediaSource] { sources.filter { $0.type == .danmaku } }
    var cloudSources: [MediaSource] { sources.filter { $0.type == .cloud && $0.enabled && !$0.stale } }
    var allCloudSources: [MediaSource] { sources.filter { $0.type == .cloud } }

    /// 当前点播源：优先持久化选中的；设定全部源时当前源仍是其中之一
    var currentCMS: MediaSource? {
        if let id = selectedCMSID, let found = cmsSources.first(where: { $0.id == id }) {
            return found
        }
        return cmsSources.first
    }
    var currentLive: MediaSource? {
        if let id = selectedLiveID, let found = liveSources.first(where: { $0.id == id }) {
            return found
        }
        return liveSources.first
    }

    /// 已选取的拉取源（多选）；取消全部后为空，不自动回退
    var selectedCMSSources: [MediaSource] {
        cmsSources.filter { selectedCMSIDs.contains($0.id) }
    }
    func isSelectedCMS(_ source: MediaSource) -> Bool {
        selectedCMSSources.contains { $0.id == source.id }
    }
    func toggleCMSSelection(_ source: MediaSource) {
        guard !sourceLocked else { return }
        // 选源列表显示全部点播源（含已禁用/已失效）；点选即重新启用，避免导入了却选不了
        if let i = sources.firstIndex(where: { $0.id == source.id }),
           !sources[i].enabled || sources[i].stale {
            sources[i].enabled = true
            sources[i].stale = false
        }
        var set = Set(selectedCMSSources.map { $0.id })
        if set.contains(source.id) {
            set.remove(source.id)
        } else {
            set.insert(source.id)
        }
        selectedCMSIDs = set
        if let first = cmsSources.first(where: { set.contains($0.id) }) {
            selectedCMSID = first.id
        }
    }
    /// 全部选取：所有启用的点播源一起拉取
    func selectAllCMS() {
        guard !sourceLocked else { return }
        // 全部选取包含已禁用/已失效的点播源，一并重新启用
        for i in sources.indices where sources[i].type == .cms {
            sources[i].enabled = true
            sources[i].stale = false
        }
        let all = cmsSources
        guard !all.isEmpty else { return }
        selectedCMSIDs = Set(all.map { $0.id })
        if let first = all.first { selectedCMSID = first.id }
    }
    /// 取消全部选取
    func deselectAllCMS() {
        guard !sourceLocked else { return }
        selectedCMSIDs = []
        selectedCMSID = nil
    }
    func selectCMS(_ source: MediaSource) {
        if sourceLocked {
            // 设定全部源时只换当前源，全部选取保持不变
            if cmsSources.contains(where: { $0.id == source.id }) {
                selectedCMSID = source.id
            }
            return
        }
        selectedCMSID = source.id
        if !selectedCMSIDs.contains(source.id) { selectedCMSIDs.insert(source.id) }
    }
    func selectLive(_ source: MediaSource) { selectedLiveID = source.id }

    /// 导入/添加后若还没有选取任何源，自动选取第一个点播源，
    /// 首页监听选取变化会自动加载；已有选取时不打扰用户选择
    private func autoSelectIfNone(preferring preferred: MediaSource? = nil) {
        if sourceLocked { applyAllCMSSources(); return }
        guard selectedCMSSources.isEmpty else { return }
        var candidate: MediaSource? = nil
        if let pref = preferred {
            candidate = cmsSources.first(where: { $0.url == pref.url && $0.type == .cms })
        }
        if candidate == nil { candidate = cmsSources.first }
        guard let candidate = candidate else { return }
        selectedCMSIDs = [candidate.id]
        selectedCMSID = candidate.id
    }

    func add(name: String, url: String, type: SourceType) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        let source = MediaSource(name: trimmedName.isEmpty ? "未命名源" : trimmedName,
                                 url: trimmedURL, type: type)
        sources.append(source)
        if type == .cms {
            if sourceLocked { applyAllCMSSources() }
            else { autoSelectIfNone(preferring: source) }
        }
    }

    @discardableResult
    func addImported(_ newSources: [MediaSource]) -> Int {
        var added = 0
        for src in newSources {
            if let i = sources.firstIndex(where: { $0.url == src.url && $0.type == src.type }) {
                // 重复导入也重新启用，避免源在列表里却被过滤掉显示 0/0
                sources[i].enabled = true
                sources[i].stale = false
            } else {
                sources.append(src); added += 1
            }
        }
        if sourceLocked { applyAllCMSSources() }
        else { autoSelectIfNone(preferring: newSources.first(where: { $0.type == .cms })) }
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
        if sourceLocked { applyAllCMSSources() }
    }

    func delete(_ source: MediaSource) {
        sources.removeAll { $0.id == source.id }
        selectedCMSIDs.remove(source.id)
        if sourceLocked { applyAllCMSSources() }
        else if selectedCMSID == source.id { selectedCMSID = cmsSources.first?.id }
        if selectedLiveID == source.id { selectedLiveID = liveSources.first?.id }
    }

    // MARK: - JSON 配置订阅（分组 + 自动更新）

    func subscription(id: UUID?) -> SourceSubscription? {
        guard let id = id else { return nil }
        return subscriptions.first { $0.id == id }
    }

    /// 导入/更新一个 JSON 配置：按名称建分组（同 URL 复用），站点打上分组标记合并去重，
    /// 配置里已消失的站点标记失效（stale），重新出现的恢复。
    @discardableResult
    func applySubscription(name: String, url: String, autoUpdate: Bool,
                           result: TVBoxImportResult,
                           autoSelect: Bool = true) -> (added: Int, total: Int, stale: Int) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var sub: SourceSubscription
        if !url.isEmpty, let existing = subscriptions.first(where: { $0.url == url }) {
            sub = existing
            if !trimmedName.isEmpty { sub.name = trimmedName }
            sub.autoUpdate = autoUpdate
        } else {
            sub = SourceSubscription(name: trimmedName.isEmpty ? defaultSubName(url: url) : trimmedName,
                                     url: url, autoUpdate: autoUpdate)
            subscriptions.append(sub)
        }
        sub.lastUpdated = Date()
        sub.lastError = nil
        sub.siteCount = result.totalSites
        sub.skipped = result.skipped
        if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) { subscriptions[i] = sub }

        let incoming = result.cmsSites + result.liveSources + result.danmakuSources
        let incomingKeys = Set(incoming.map { $0.type.rawValue + "|" + $0.url })
        var added = 0
        var updated = sources
        for var src in incoming {
            src.subscriptionID = sub.id
            src.stale = false
            if let i = updated.firstIndex(where: { $0.url == src.url && $0.type == src.type }) {
                // 已存在：保留 id；手动导入重新启用（自动刷新保留用户禁用状态）
                src.id = updated[i].id
                src.enabled = autoSelect ? true : updated[i].enabled
                updated[i] = src
            } else {
                updated.append(src); added += 1
            }
        }
        var staleCount = 0
        for i in updated.indices where updated[i].subscriptionID == sub.id {
            let key = updated[i].type.rawValue + "|" + updated[i].url
            if !incomingKeys.contains(key) && !updated[i].stale {
                updated[i].stale = true
                staleCount += 1
            }
        }
        sources = updated
        // 手动导入后自动选取并加载；订阅自动刷新不抢用户「取消全部」；
        // 设定全部源时新导入/更新的源也全部纳入选取
        if sourceLocked {
            applyAllCMSSources()
        } else if autoSelect {
            autoSelectIfNone(preferring: result.cmsSites.first)
        }
        return (added, incoming.count, staleCount)
    }

    private func defaultSubName(url: String) -> String {
        if let host = URL(string: url)?.host, !host.isEmpty { return host }
        return "JSON配置"
    }

    /// 刷新单个订阅（重新拉取 JSON 合并更新）
    func refreshSubscription(_ sub: SourceSubscription) async -> String {
        guard !sub.url.isEmpty else { return "粘贴文本导入的配置不能自动更新" }
        guard !refreshingSubscriptions.contains(sub.id) else { return "正在更新…" }
        refreshingSubscriptions.insert(sub.id)
        defer { refreshingSubscriptions.remove(sub.id) }
        do {
            let result = try await TVBoxService.load(input: sub.url)
            let outcome = applySubscription(name: sub.name, url: sub.url,
                                            autoUpdate: sub.autoUpdate, result: result,
                                            autoSelect: false)
            return "已更新「\(sub.name)」：共 \(outcome.total) 个源，新增 \(outcome.added)，失效 \(outcome.stale)"
        } catch {
            if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                subscriptions[i].lastError = error.localizedDescription
            }
            return "更新失败：\(error.localizedDescription)"
        }
    }

    /// 启动/回前台自动更新到期的订阅（距上次更新超过 1 小时）
    func autoRefreshSubscriptions() {
        let due = subscriptions.filter {
            $0.autoUpdate && !$0.url.isEmpty &&
            ($0.lastUpdated == nil || Date().timeIntervalSince($0.lastUpdated!) > 3600)
        }
        for sub in due {
            Task { _ = await refreshSubscription(sub) }
        }
    }

    func setSubscriptionEnabled(_ sub: SourceSubscription, _ enabled: Bool) {
        for i in sources.indices where sources[i].subscriptionID == sub.id {
            sources[i].enabled = enabled
        }
    }

    func deleteSubscription(_ sub: SourceSubscription, deleteSources: Bool) {
        if deleteSources {
            sources.removeAll { $0.subscriptionID == sub.id }
        } else {
            for i in sources.indices where sources[i].subscriptionID == sub.id {
                sources[i].subscriptionID = nil
                sources[i].stale = false
            }
        }
        subscriptions.removeAll { $0.id == sub.id }
        if sourceLocked { applyAllCMSSources() }
    }

    func renameSubscription(_ sub: SourceSubscription, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = subscriptions.firstIndex(where: { $0.id == sub.id }) else { return }
        subscriptions[i].name = trimmed
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    private func saveSubscriptions() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            UserDefaults.standard.set(data, forKey: subKey)
        }
    }
}

// MARK: - 收藏（恢复：只删本地下载，收藏保留）
final class FavoriteStore: ObservableObject {
    @Published var items: [FavoriteItem] = [] { didSet { save() } }
    private let key = "cattvnative.favorites.v1"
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
