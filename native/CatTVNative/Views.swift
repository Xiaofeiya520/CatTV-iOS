import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            NavigationView { HomeView() }
                .navigationViewStyle(.stack)
                .tabItem { Label("首页", systemImage: "house") }
            NavigationView { SearchView() }
                .navigationViewStyle(.stack)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            NavigationView { SettingsView() }
                .navigationViewStyle(.stack)
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .accentColor(Theme.accent)
    }
}

struct PosterImage: View {
    let url: String
    var body: some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let image):
                image.resizable().aspectRatio(contentMode: .fill)
            default:
                ZStack {
                    Color.gray.opacity(0.2)
                    Image(systemName: "film").foregroundColor(.secondary)
                }
            }
        }
    }
}

struct VodCell: View {
    let item: VodItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: item.pic)
                .aspectRatio(2 / 3, contentMode: .fit)
                .cornerRadius(10)
                .clipped()
            Text(item.name).font(.subheadline).lineLimit(1)
            Text(item.remarks.isEmpty ? item.year : item.remarks)
                .font(.caption).foregroundColor(.secondary).lineLimit(1)
        }
    }
}

// MARK: - 首页：继续观看 + 海报墙

struct HomeView: View {
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @State private var items: [VodItem] = []
    @State private var categories: [CMSCategory] = []
    @State private var categoryID: String? = nil
    @State private var loading = false
    @State private var errorText = ""

    private var columns: [GridItem] {
        let count = UIDevice.current.userInterfaceIdiom == .pad ? 6 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !history.records.isEmpty {
                    HStack {
                        Text("继续观看").font(.headline)
                        Spacer()
                        Button("清空") { history.clear() }
                            .font(.caption).padding(.horizontal, 10).padding(.vertical, 5)
                            .glass(cornerRadius: 14)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(history.records.prefix(10)) { record in
                                VStack(alignment: .leading, spacing: 4) {
                                    PosterImage(url: record.pic)
                                        .frame(width: 110, height: 62)
                                        .cornerRadius(8).clipped()
                                    Text(record.name).font(.caption).lineLimit(1)
                                    Text(record.episodeName).font(.caption2)
                                        .foregroundColor(.secondary).lineLimit(1)
                                }
                                .frame(width: 110)
                            }
                        }
                    }
                }
                if !categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            categoryChip(name: "全部", id: nil)
                            ForEach(categories) { cat in
                                categoryChip(name: cat.name, id: cat.id)
                            }
                        }
                    }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if store.cmsSources.isEmpty {
                    VStack(spacing: 10) {
                        Text("还没有影视源").font(.headline)
                        Text("到设置里粘贴 CMS / TVBox 配置导入")
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 60)
                } else if !errorText.isEmpty && items.isEmpty {
                    VStack(spacing: 10) {
                        Text(errorText).font(.subheadline).foregroundColor(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 60)
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(items) { item in
                            NavigationLink(destination: DetailView(item: item)) {
                                VodCell(item: item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("CatTV")
        .task { await load() }
        .refreshable { await load() }
    }

    private func categoryChip(name: String, id: String?) -> some View {
        Button(name) {
            categoryID = id
            Task { await load() }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(categoryID == id ? Theme.accent : Color.gray.opacity(0.15))
        .foregroundColor(categoryID == id ? .black : .primary)
        .cornerRadius(14)
    }

    private func load() async {
        guard let source = store.currentCMS else { return }
        loading = items.isEmpty
        errorText = ""
        do {
            let page = try await CMSService.fetch(base: source.url, page: 1,
                                                  categoryID: categoryID, keyword: nil)
            categories = page.categories
            items = page.items.map { item in
                var item = item
                item.sourceName = source.name
                item.sourceURL = source.url
                return item
            }
        } catch {
            errorText = "加载失败，检查源或网络"
        }
        loading = false
    }
}

// MARK: - 搜索（聚合多源）

struct SearchView: View {
    @EnvironmentObject var store: SourceStore
    @State private var keyword = ""
    @State private var results: [VodItem] = []
    @State private var searching = false

    private var columns: [GridItem] {
        let count = UIDevice.current.userInterfaceIdiom == .pad ? 6 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
    }

    var body: some View {
        ScrollView {
            if searching {
                ProgressView().padding(.top, 40)
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(results) { item in
                        NavigationLink(destination: DetailView(item: item)) {
                            VStack(alignment: .leading, spacing: 2) {
                                VodCell(item: item)
                                if !item.sourceName.isEmpty {
                                    Text(item.sourceName).font(.caption2)
                                        .foregroundColor(Theme.accent).lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("搜索")
        .searchable(text: $keyword, prompt: "片名")
        .onSubmit(of: .search) { Task { await search() } }
    }

    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searching = true
        results = await AggregateSearch.search(keyword: kw, sources: store.cmsSources)
        searching = false
    }
}

// MARK: - 详情：左海报右信息 + 线路胶囊 + 选集网格

struct DetailView: View {
    @EnvironmentObject var store: SourceStore
    @State var item: VodItem
    @State private var groupIndex = 0
    @State private var playing: PlayContext? = nil

    private var groups: [PlayGroup] { CMSService.playGroups(from: item) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    PosterImage(url: item.pic)
                        .frame(width: UIDevice.current.userInterfaceIdiom == .pad ? 170 : 120)
                        .aspectRatio(2 / 3, contentMode: .fit)
                        .cornerRadius(12).clipped()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name).font(.title3.bold())
                        metaLine([item.year, item.area, item.typeName, item.lang])
                        if !item.score.isEmpty {
                            Text("评分 \(item.score)").font(.caption)
                                .foregroundColor(Theme.accent)
                        }
                        if !item.actor.isEmpty {
                            Text("主演：\(item.actor)").font(.caption)
                                .foregroundColor(.secondary).lineLimit(2)
                        }
                        if !item.director.isEmpty {
                            Text("导演：\(item.director)").font(.caption)
                                .foregroundColor(.secondary).lineLimit(1)
                        }
                        if !item.sourceName.isEmpty {
                            Text(item.sourceName).font(.caption2)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .glass(cornerRadius: 10)
                        }
                    }
                    Spacer()
                }
                if !item.content.isEmpty {
                    Text(item.content).font(.subheadline)
                        .foregroundColor(.secondary)
                }
                if groups.isEmpty {
                    Text("这个源没有可播放线路").foregroundColor(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                                Button(group.name) { groupIndex = index }
                                    .font(.caption)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(groupIndex == index ? Theme.accent : Color.gray.opacity(0.15))
                                    .foregroundColor(groupIndex == index ? .black : .primary)
                                    .cornerRadius(14)
                            }
                        }
                    }
                    let episodes = groups[min(groupIndex, groups.count - 1)].episodes
                    Text("共\(episodes.count)集").font(.caption).foregroundColor(.secondary)
                    LazyVGrid(columns: episodeColumns, spacing: 10) {
                        ForEach(Array(episodes.enumerated()), id: \.offset) { index, episode in
                            Button(episode.name) {
                                playing = PlayContext(item: item, groups: groups,
                                                      groupIndex: groupIndex, episodeIndex: index)
                            }
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .glass(cornerRadius: 10)
                        }
                    }
                }
            }
            .padding()
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playing) { context in
            PlayerView(context: context)
        }
        .task { await loadDetail() }
    }

    private var episodeColumns: [GridItem] {
        let count = UIDevice.current.userInterfaceIdiom == .pad ? 8 : 4
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: count)
    }

    private func metaLine(_ parts: [String]) -> some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.caption).foregroundColor(.secondary)
    }

    private func loadDetail() async {
        guard item.playURL.isEmpty, !item.sourceURL.isEmpty else { return }
        // 聚合搜索的 id 带 "源地址|" 前缀防撞，拉详情前剥掉
        let rawID = item.id.hasPrefix(item.sourceURL + "|")
            ? String(item.id.dropFirst(item.sourceURL.count + 1)) : item.id
        if let detail = try? await CMSService.fetchDetail(base: item.sourceURL, id: rawID) {
            var merged = detail
            merged.sourceName = item.sourceName
            merged.sourceURL = item.sourceURL
            item = merged
        }
    }
}

struct PlayContext: Identifiable {
    let id = UUID()
    var item: VodItem
    var groups: [PlayGroup]
    var groupIndex: Int
    var episodeIndex: Int
}

// MARK: - 设置：源导入与管理

struct SettingsView: View {
    @EnvironmentObject var store: SourceStore
    @State private var importText = ""
    @State private var importResult = ""
    @State private var importing = false
    @State private var newName = ""
    @State private var newURL = ""

    var body: some View {
        Form {
            Section("粘贴配置导入") {
                TextField("CMS 地址或 TVBox 配置链接", text: $importText)
                    .autocapitalization(.none).disableAutocorrection(true)
                Button(importing ? "导入中…" : "导入") {
                    Task { await importConfig() }
                }
                .disabled(importing || importText.trimmingCharacters(in: .whitespaces).isEmpty)
                if !importResult.isEmpty {
                    Text(importResult).font(.caption).foregroundColor(.secondary)
                }
                Text("TVBox 配置里 JS/JAR 蜘蛛站（type=3）iOS 不支持，会自动跳过，只导入 CMS/直播/弹幕源。")
                    .font(.caption2).foregroundColor(.secondary)
            }
            Section("手动添加 CMS 源") {
                TextField("名称", text: $newName)
                TextField("地址", text: $newURL)
                    .autocapitalization(.none).disableAutocorrection(true)
                Button("添加") {
                    store.add(name: newName.isEmpty ? "影视源" : newName,
                              url: newURL.trimmingCharacters(in: .whitespaces), type: .cms)
                    newName = ""; newURL = ""
                }
                .disabled(newURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section("影视源（\(store.allCMSSources.count)）") {
                ForEach(store.allCMSSources) { source in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                            Text(source.url).font(.caption2)
                                .foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if store.currentCMS?.id == source.id {
                            Image(systemName: "checkmark").foregroundColor(Theme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { store.selectCMS(source) }
                }
                .onDelete { offsets in
                    offsets.map { store.allCMSSources[$0] }.forEach { store.delete($0) }
                }
            }
            if !store.subscriptions.isEmpty {
                Section("配置订阅") {
                    ForEach(store.subscriptions) { sub in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sub.name)
                            Text("\(sub.siteCount) 个源 · 跳过 \(sub.skipped)")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section("关于") {
                Text("CatTV Native 0.1.0 · 原生播放器一期").font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("设置")
    }

    private func importConfig() async {
        let input = importText.trimmingCharacters(in: .whitespacesAndNewlines)
        importing = true
        importResult = ""
        // 先按 TVBox 配置试，失败再当单个 CMS 源加
        if let result = try? await TVBoxService.load(input: input),
           !(result.cmsSites.isEmpty && result.liveSources.isEmpty) {
            let summary = store.applySubscription(name: "配置订阅", url: input,
                                                  autoUpdate: true, result: result)
            importResult = "导入完成：点播 \(result.cmsSites.count) 个、直播 \(result.liveSources.count) 个（新增 \(summary.added)），跳过 \(result.skipped) 个蜘蛛站"
        } else {
            store.add(name: "影视源", url: input, type: .cms)
            importResult = "已添加为 CMS 源"
        }
        importing = false
    }
}
