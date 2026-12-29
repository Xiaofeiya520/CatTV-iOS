import SwiftUI
import AVKit

// MARK: - 主题

enum Theme {
    static let bg = Color(red: 0.035, green: 0.047, blue: 0.063)
    static let card = Color(red: 0.09, green: 0.11, blue: 0.13)
    static let cardLight = Color(red: 0.13, green: 0.16, blue: 0.19)
    static let accent = Color(red: 0.16, green: 0.85, blue: 0.55)
    static let score = Color(red: 1.0, green: 0.72, blue: 0.25)
    static let secondary = Color.white.opacity(0.55)
}

// MARK: - 根视图（iPad 侧边栏 / iPhone 底部 Tab）

enum AppTab: String, CaseIterable, Identifiable {
    case home = "首页"
    case channel = "频道"
    case live = "直播"
    case mine = "我的"
    case settings = "设置"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .channel: return "square.grid.2x2.fill"
        case .live: return "tv.fill"
        case .mine: return "person.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct ContentView: View {
    @Environment(\.horizontalSizeClass) var sizeClass
    @State private var tab: AppTab = .home

    var body: some View {
        Group {
            if sizeClass == .regular {
                HStack(spacing: 0) {
                    sidebar
                    Divider().background(Color.white.opacity(0.08))
                    tabContent
                }
            } else {
                TabView(selection: $tab) {
                    ForEach(AppTab.allCases) { t in
                        view(for: t)
                            .tabItem { Label(t.rawValue, systemImage: t.icon) }
                            .tag(t)
                    }
                }
                .accentColor(Theme.accent)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var sidebar: some View {
        VStack(spacing: 6) {
            Text("🐱").font(.system(size: 30)).padding(.vertical, 14)
            ForEach([AppTab.home, .channel, .live, .mine]) { t in
                sidebarButton(t)
            }
            Spacer()
            sidebarButton(.settings)
        }
        .frame(width: 76)
        .padding(.vertical, 10)
        .background(Theme.bg)
    }

    private func sidebarButton(_ t: AppTab) -> some View {
        Button {
            tab = t
        } label: {
            VStack(spacing: 4) {
                Image(systemName: t.icon).font(.system(size: 19))
                Text(t.rawValue).font(.caption2)
            }
            .foregroundColor(tab == t ? Theme.accent : Theme.secondary)
            .frame(width: 60, height: 56)
            .background(tab == t ? Theme.accent.opacity(0.14) : Color.clear)
            .cornerRadius(14)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var tabContent: some View {
        view(for: tab)
    }

    @ViewBuilder
    private func view(for t: AppTab) -> some View {
        switch t {
        case .home: HomeView()
        case .channel: ChannelView()
        case .live: LiveView()
        case .mine: MineView()
        case .settings: SettingsView()
        }
    }
}

struct EmptySourceView: View {
    var text: String
    var body: some View {
        VStack(spacing: 12) {
            Text("🐱").font(.system(size: 56))
            Text(text).foregroundColor(Theme.secondary).multilineTextAlignment(.center)
            Text("到「设置」里添加你自己的源").font(.footnote).foregroundColor(Theme.secondary)
        }.padding()
    }
}

struct PosterImage: View {
    var urlString: String
    var body: some View {
        AsyncImage(url: URL(string: urlString)) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Theme.cardLight.overlay(Text("🐱").font(.title2))
        }
    }
}

// MARK: - 首页

struct HomeView: View {
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @State private var selectedSourceID: UUID?
    @State private var categories: [CMSCategory] = []
    @State private var selectedCategory: String?
    @State private var recommend: [VodItem] = []
    @State private var sections: [(category: CMSCategory, items: [VodItem])] = []
    @State private var listItems: [VodItem] = []
    @State private var page = 1
    @State private var pageCount = 1
    @State private var keyword = ""
    @State private var searching = false
    @State private var loading = false
    @State private var errorText: String?
    @State private var bannerIndex = 0

    private var source: MediaSource? {
        store.cmsSources.first { $0.id == selectedSourceID } ?? store.cmsSources.first
    }
    private var isListMode: Bool { searching || selectedCategory != nil }
    private var bannerItems: [VodItem] {
        Array(recommend.filter { !$0.pic.isEmpty }.prefix(5))
    }
    private var rankItems: [VodItem] { Array(recommend.prefix(5)) }

    var body: some View {
        NavigationView {
            Group {
                if store.cmsSources.isEmpty {
                    EmptySourceView(text: "还没有点播源")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        topBar
                        content
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .task {
            if recommend.isEmpty && !loading { await reloadHome() }
        }
        .onChange(of: store.sources.count) { _ in
            selectedCategory = nil; keyword = ""; searching = false
            Task { await reloadHome() }
        }
    }

    // 顶部：分类横排 + 搜索框 + 选源
    private var topBar: some View {
        HStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    topTab(name: "推荐", id: nil)
                    ForEach(categories) { c in topTab(name: c.name, id: c.id) }
                }
                .padding(.horizontal, 4)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary).font(.subheadline)
                TextField("片名、演员或拼音", text: $keyword)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .foregroundColor(.white)
                    .onSubmit { startSearch() }
                if searching {
                    Button {
                        keyword = ""; searching = false
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(Theme.secondary)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Theme.card)
            .cornerRadius(10)
            .frame(width: sizeClass == .regular ? 300 : 170)
            Menu {
                ForEach(store.cmsSources) { s in
                    Button(s.name) {
                        selectedSourceID = s.id
                        selectedCategory = nil; searching = false; keyword = ""
                        Task { await reloadHome() }
                    }
                }
            } label: {
                Image(systemName: "server.rack").foregroundColor(Theme.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func topTab(name: String, id: String?) -> some View {
        let selected = !searching && selectedCategory == id
        return Button {
            searching = false; keyword = ""
            selectedCategory = id
            if id != nil { Task { await reloadList() } }
        } label: {
            VStack(spacing: 5) {
                Text(name)
                    .font(selected ? .headline : .body)
                    .foregroundColor(selected ? Theme.accent : .white.opacity(0.85))
                    .lineLimit(1)
                RoundedRectangle(cornerRadius: 2)
                    .fill(selected ? Theme.accent : Color.clear)
                    .frame(width: 22, height: 3)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var content: some View {
        if loading && recommend.isEmpty && listItems.isEmpty {
            Spacer(); ProgressView("加载中…").foregroundColor(Theme.secondary); Spacer()
        } else if let errorText = errorText, recommend.isEmpty, listItems.isEmpty {
            Spacer()
            VStack(spacing: 10) {
                Text(errorText).foregroundColor(Theme.secondary)
                Button("重试") { Task { await reloadHome() } }.foregroundColor(Theme.accent)
            }
            Spacer()
        } else if isListMode {
            listContent
        } else {
            homeContent
        }
    }

    // 推荐主页：横幅 + 排行榜 + 继续观看 + 分类横排
    private var homeContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if !bannerItems.isEmpty {
                    if sizeClass == .regular {
                        HStack(alignment: .top, spacing: 16) {
                            banner.frame(maxWidth: .infinity)
                            if !rankItems.isEmpty { rankCard.frame(width: 320) }
                        }
                    } else {
                        banner
                        if !rankItems.isEmpty { rankCard }
                    }
                }
                if !history.records.isEmpty {
                    continueWatching
                }
                ForEach(sections, id: \.category.id) { section in
                    posterRow(title: section.category.name, items: section.items,
                              moreCategory: section.category)
                }
                if sections.isEmpty && !recommend.isEmpty {
                    posterRow(title: "主页推荐", items: recommend, moreCategory: nil)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    private var banner: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $bannerIndex) {
                ForEach(Array(bannerItems.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(destination: DetailView(item: item, source: source)) {
                        ZStack(alignment: .bottomLeading) {
                            PosterImage(urlString: item.pic)
                                .frame(maxWidth: .infinity)
                                .frame(height: sizeClass == .regular ? 340 : 215)
                                .clipped()
                            LinearGradient(colors: [.black.opacity(0.75), .clear],
                                           startPoint: .bottom, endPoint: .center)
                            HStack(alignment: .bottom) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.name).font(.title2).bold().foregroundColor(.white).lineLimit(1)
                                    HStack(spacing: 8) {
                                        if !item.score.isEmpty && item.score != "0" && item.score != "0.0" {
                                            Text(item.score).foregroundColor(Theme.score).bold()
                                        }
                                        Text([item.year, item.typeName, item.area]
                                            .filter { !$0.isEmpty }.joined(separator: " "))
                                            .foregroundColor(.white.opacity(0.8))
                                    }.font(.subheadline)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 46))
                                    .foregroundColor(.white)
                            }
                            .padding(18)
                        }
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: sizeClass == .regular ? 340 : 215)
            HStack(spacing: 6) {
                ForEach(bannerItems.indices, id: \.self) { i in
                    Capsule()
                        .fill(i == bannerIndex ? Theme.accent : Color.white.opacity(0.4))
                        .frame(width: i == bannerIndex ? 16 : 6, height: 4)
                }
            }
            .padding(.bottom, 10)
        }
        .cornerRadius(16)
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            guard bannerItems.count > 1 else { return }
            withAnimation { bannerIndex = (bannerIndex + 1) % bannerItems.count }
        }
    }

    private var rankCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("热播榜").font(.headline).foregroundColor(.white)
                Spacer()
                if let first = categories.first {
                    Button("更多 ›") {
                        selectedCategory = first.id
                        Task { await reloadList() }
                    }.font(.subheadline).foregroundColor(Theme.secondary)
                }
            }
            ForEach(Array(rankItems.enumerated()), id: \.element.id) { index, item in
                NavigationLink(destination: DetailView(item: item, source: source)) {
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.headline)
                            .foregroundColor(index < 3 ? Theme.score : Theme.secondary)
                            .frame(width: 18)
                        PosterImage(urlString: item.pic)
                            .frame(width: 38, height: 52).clipped().cornerRadius(5)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).foregroundColor(.white).lineLimit(1)
                            Text([item.typeName, item.year].filter { !$0.isEmpty }
                                .joined(separator: " · "))
                                .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                        }
                        Spacer()
                        if !item.score.isEmpty && item.score != "0" && item.score != "0.0" {
                            Text(item.score).foregroundColor(Theme.score).font(.subheadline)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Theme.card)
        .cornerRadius(16)
    }

    private var continueWatching: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title: "继续观看", moreCategory: nil)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(history.records.prefix(12)) { record in
                        ZStack(alignment: .topTrailing) {
                            NavigationLink(destination: PlayerView(
                                title: "\(record.name) \(record.episodeName)",
                                urlString: record.episodeURL,
                                record: record)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack {
                                        PosterImage(urlString: record.pic)
                                            .frame(width: 230, height: 130).clipped().cornerRadius(12)
                                        Image(systemName: "play.circle.fill")
                                            .font(.system(size: 38)).foregroundColor(.white.opacity(0.92))
                                        if record.duration > 0 {
                                            VStack {
                                                Spacer()
                                                GeometryReader { geo in
                                                    ZStack(alignment: .leading) {
                                                        Rectangle().fill(Color.white.opacity(0.25))
                                                        Rectangle().fill(Theme.accent)
                                                            .frame(width: geo.size.width *
                                                                   min(max(record.position / record.duration, 0), 1))
                                                    }
                                                }
                                                .frame(height: 3)
                                            }
                                            .frame(width: 230, height: 130)
                                            .cornerRadius(12)
                                        }
                                    }
                                    Text(record.name).foregroundColor(.white).lineLimit(1)
                                    Text(continueSubtitle(record))
                                        .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                                }
                                .frame(width: 230, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            Button {
                                history.remove(record)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white.opacity(0.85))
                                    .background(Circle().fill(Color.black.opacity(0.45)))
                            }
                            .padding(6)
                        }
                    }
                }
            }
        }
    }

    private func continueSubtitle(_ record: WatchRecord) -> String {
        var parts: [String] = []
        if !record.episodeName.isEmpty { parts.append(record.episodeName) }
        if record.duration > record.position, record.position > 0 {
            parts.append("剩余 \(Int((record.duration - record.position) / 60)) 分钟")
        }
        return parts.joined(separator: " · ")
    }

    private func sectionHeader(title: String, moreCategory: CMSCategory?) -> some View {
        HStack {
            Text(title).font(.title3).bold().foregroundColor(.white)
            Spacer()
            if let category = moreCategory {
                Button("更多 ›") {
                    selectedCategory = category.id
                    Task { await reloadList() }
                }.font(.subheadline).foregroundColor(Theme.secondary)
            }
        }
    }

    private func posterRow(title: String, items: [VodItem], moreCategory: CMSCategory?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title: title, moreCategory: moreCategory)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(items.prefix(15)) { item in
                        NavigationLink(destination: DetailView(item: item, source: source)) {
                            VodCell(item: item).frame(width: 128)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // 分类 / 搜索列表
    private var listContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 14)], spacing: 18) {
                ForEach(listItems) { item in
                    NavigationLink(destination: DetailView(item: item, source: source)) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                }
            }
            .padding(16)
            if listItems.isEmpty && !loading {
                Text("没有找到内容").foregroundColor(Theme.secondary).padding(.top, 40)
            }
            if page < pageCount {
                Button(loading ? "加载中…" : "加载更多") {
                    Task { await loadMore() }
                }
                .foregroundColor(Theme.accent)
                .padding(.bottom, 24)
            }
        }
    }

    private func startSearch() {
        guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searching = true
        Task { await reloadList() }
    }

    private func reloadHome() async {
        guard let source = source else { return }
        loading = true; errorText = nil; bannerIndex = 0
        do {
            let result = try await CMSService.fetch(base: source.url, page: 1,
                                                    categoryID: nil, keyword: nil)
            categories = result.categories
            recommend = result.items
            // 取前几个分类各拉一排海报
            var loaded: [(category: CMSCategory, items: [VodItem])] = []
            for category in categories.prefix(5) {
                if let page = try? await CMSService.fetch(base: source.url, page: 1,
                                                          categoryID: category.id, keyword: nil),
                   !page.items.isEmpty {
                    loaded.append((category: category, items: page.items))
                }
            }
            sections = loaded
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
            recommend = []; sections = []
        }
        loading = false
    }

    private func reloadList() async {
        guard let source = source else { return }
        loading = true; page = 1
        do {
            let result = try await CMSService.fetch(
                base: source.url, page: 1,
                categoryID: searching ? nil : selectedCategory,
                keyword: searching ? keyword : nil)
            if categories.isEmpty { categories = result.categories }
            listItems = result.items
            pageCount = result.pageCount
        } catch {
            listItems = []
            errorText = "加载失败：\(error.localizedDescription)"
        }
        loading = false
    }

    private func loadMore() async {
        guard let source = source, page < pageCount, !loading else { return }
        loading = true
        do {
            let result = try await CMSService.fetch(
                base: source.url, page: page + 1,
                categoryID: searching ? nil : selectedCategory,
                keyword: searching ? keyword : nil)
            page += 1
            listItems.append(contentsOf: result.items)
            pageCount = result.pageCount
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
        }
        loading = false
    }
}

struct VodCell: View {
    var item: VodItem
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: item.pic)
                    .frame(height: 175)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .cornerRadius(10)
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption2).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.65)).cornerRadius(4)
                        .padding(5)
                }
                if !item.score.isEmpty && item.score != "0" && item.score != "0.0" {
                    VStack {
                        HStack {
                            Spacer()
                            Text(item.score).font(.caption2).bold().foregroundColor(Theme.score)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.black.opacity(0.65)).cornerRadius(4)
                        }
                        Spacer()
                    }.padding(5)
                }
            }
            Text(item.name).font(.subheadline).lineLimit(1).foregroundColor(.white)
            Text([item.year, item.typeName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
        }
    }
}

// MARK: - 频道（分类总览）

struct ChannelView: View {
    @EnvironmentObject var store: SourceStore
    @State private var categories: [CMSCategory] = []
    @State private var loading = false
    @State private var selectedSourceID: UUID?

    private var source: MediaSource? {
        store.cmsSources.first { $0.id == selectedSourceID } ?? store.cmsSources.first
    }

    var body: some View {
        NavigationView {
            Group {
                if store.cmsSources.isEmpty {
                    EmptySourceView(text: "还没有点播源")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading && categories.isEmpty {
                    ProgressView("加载分类…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 14) {
                            ForEach(categories) { category in
                                NavigationLink(destination: CategoryListView(category: category, source: source)) {
                                    HStack {
                                        Text(category.name).font(.headline).foregroundColor(.white)
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .foregroundColor(Theme.secondary).font(.caption)
                                    }
                                    .padding(.horizontal, 16).frame(height: 64)
                                    .background(Theme.card).cornerRadius(14)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                        if categories.isEmpty {
                            Text("这个源没有返回分类").foregroundColor(Theme.secondary).padding(.top, 40)
                        }
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("频道")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if store.cmsSources.count > 1 {
                        Menu {
                            ForEach(store.cmsSources) { s in
                                Button(s.name) {
                                    selectedSourceID = s.id
                                    Task { await reload() }
                                }
                            }
                        } label: {
                            Label(source?.name ?? "选源", systemImage: "server.rack")
                                .foregroundColor(Theme.secondary)
                        }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task { if categories.isEmpty { await reload() } }
    }

    private func reload() async {
        guard let source = source else { return }
        loading = true
        if let result = try? await CMSService.fetch(base: source.url, page: 1,
                                                    categoryID: nil, keyword: nil) {
            categories = result.categories
        }
        loading = false
    }
}

struct CategoryListView: View {
    var category: CMSCategory
    var source: MediaSource?
    @State private var items: [VodItem] = []
    @State private var page = 1
    @State private var pageCount = 1
    @State private var loading = false

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 14)], spacing: 18) {
                ForEach(items) { item in
                    NavigationLink(destination: DetailView(item: item, source: source)) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                }
            }
            .padding(16)
            if page < pageCount {
                Button(loading ? "加载中…" : "加载更多") {
                    Task { await load(next: page + 1) }
                }
                .foregroundColor(Theme.accent)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(category.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { if items.isEmpty { await load(next: 1) } }
    }

    private func load(next: Int) async {
        guard let source = source, !loading else { return }
        loading = true
        if let result = try? await CMSService.fetch(base: source.url, page: next,
                                                    categoryID: category.id, keyword: nil) {
            page = next
            pageCount = result.pageCount
            if next == 1 { items = result.items } else { items.append(contentsOf: result.items) }
        }
        loading = false
    }
}

// MARK: - 我的（观看历史）

struct MineView: View {
    @EnvironmentObject var history: HistoryStore

    var body: some View {
        NavigationView {
            Group {
                if history.records.isEmpty {
                    VStack(spacing: 12) {
                        Text("🐱").font(.system(size: 56))
                        Text("还没有观看记录").foregroundColor(Theme.secondary)
                        Text("播放过的影片会出现在这里，首页也能继续观看")
                            .font(.footnote).foregroundColor(Theme.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(history.records) { record in
                            NavigationLink(destination: PlayerView(
                                title: "\(record.name) \(record.episodeName)",
                                urlString: record.episodeURL,
                                record: record)) {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: record.pic)
                                        .frame(width: 52, height: 72).clipped().cornerRadius(6)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(record.name).foregroundColor(.white).lineLimit(1)
                                        Text([record.episodeName, record.sourceName]
                                            .filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                                        if record.duration > 0 {
                                            ProgressView(value: min(max(record.position / record.duration, 0), 1))
                                                .accentColor(Theme.accent)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .listRowBackground(Theme.card)
                        }
                        .onDelete { offsets in
                            for index in offsets { history.remove(history.records[index]) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("我的")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !history.records.isEmpty {
                        Button("清空") { history.clear() }
                            .foregroundColor(Theme.secondary)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - 详情

struct DetailView: View {
    var item: VodItem
    var source: MediaSource?
    @State private var detail: VodItem?
    @State private var loading = false

    private var shown: VodItem { detail ?? item }
    private var groups: [PlayGroup] { CMSService.playGroups(from: shown) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    PosterImage(urlString: shown.pic)
                        .frame(width: 118, height: 166).clipped().cornerRadius(10)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(shown.name).font(.title3).bold().foregroundColor(.white)
                        HStack(spacing: 8) {
                            if !shown.score.isEmpty && shown.score != "0" && shown.score != "0.0" {
                                Text(shown.score).foregroundColor(Theme.score).bold()
                            }
                            if !shown.remarks.isEmpty {
                                Text(shown.remarks).foregroundColor(Theme.accent)
                            }
                        }.font(.subheadline)
                        infoLine("年份", shown.year)
                        infoLine("地区", shown.area)
                        infoLine("类型", shown.typeName)
                        infoLine("导演", shown.director)
                        infoLine("演员", shown.actor)
                    }
                }
                if !shown.content.isEmpty {
                    Text("简介").font(.headline).foregroundColor(.white)
                    Text(shown.content).font(.subheadline).foregroundColor(Theme.secondary)
                }
                if loading {
                    ProgressView("加载播放地址…")
                } else if groups.isEmpty {
                    Text("这个源没有返回可播放地址").foregroundColor(Theme.secondary)
                } else {
                    ForEach(groups) { group in
                        Text(group.name).font(.headline).foregroundColor(.white)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 10)], spacing: 10) {
                            ForEach(group.episodes) { ep in
                                NavigationLink(destination: PlayerView(
                                    title: "\(shown.name) \(ep.name)",
                                    urlString: ep.url,
                                    record: makeRecord(episode: ep))) {
                                    Text(ep.name).font(.subheadline).lineLimit(1)
                                        .foregroundColor(.white)
                                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                                        .background(Theme.cardLight).cornerRadius(9)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }.padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(shown.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if groups.isEmpty, let source = source {
                loading = true
                detail = try? await CMSService.fetchDetail(base: source.url, id: item.id)
                loading = false
            }
        }
    }

    private func makeRecord(episode: Episode) -> WatchRecord {
        WatchRecord(
            id: (source?.url ?? "") + "|" + shown.id + "|" + episode.url,
            vodID: shown.id,
            name: shown.name,
            pic: shown.pic,
            remarks: shown.remarks,
            episodeName: episode.name,
            episodeURL: episode.url,
            sourceName: source?.name ?? "",
            sourceURL: source?.url ?? "",
            position: 0,
            duration: 0,
            updatedAt: Date())
    }

    private func infoLine(_ label: String, _ value: String) -> some View {
        Group {
            if !value.isEmpty {
                Text("\(label)：\(value)").font(.caption).foregroundColor(Theme.secondary).lineLimit(2)
            }
        }
    }
}

// MARK: - 直播（M3U）

struct LiveView: View {
    @EnvironmentObject var store: SourceStore
    @State private var selectedSourceID: UUID?
    @State private var channels: [LiveChannel] = []
    @State private var keyword = ""
    @State private var loading = false
    @State private var errorText: String?

    private var source: MediaSource? {
        store.liveSources.first { $0.id == selectedSourceID } ?? store.liveSources.first
    }
    private var filtered: [LiveChannel] {
        keyword.isEmpty ? channels : channels.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
    }
    private var groups: [String] {
        var seen: [String] = []
        for c in filtered where !seen.contains(c.group) { seen.append(c.group) }
        return seen
    }

    var body: some View {
        NavigationView {
            Group {
                if store.liveSources.isEmpty {
                    EmptySourceView(text: "还没有直播源")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading && channels.isEmpty {
                    ProgressView("加载频道…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText = errorText, channels.isEmpty {
                    VStack(spacing: 10) {
                        Text(errorText).foregroundColor(Theme.secondary)
                        Button("重试") { Task { await reload() } }.foregroundColor(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(groups, id: \.self) { group in
                            Section(header: Text(group).foregroundColor(Theme.secondary)) {
                                ForEach(filtered.filter { $0.group == group }) { channel in
                                    NavigationLink(destination: PlayerView(title: channel.name, urlString: channel.url)) {
                                        HStack(spacing: 10) {
                                            AsyncImage(url: URL(string: channel.logo)) { image in
                                                image.resizable().scaledToFit()
                                            } placeholder: {
                                                Text("📺")
                                            }.frame(width: 36, height: 36)
                                            Text(channel.name).foregroundColor(.white)
                                        }
                                    }
                                    .listRowBackground(Theme.card)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $keyword, prompt: "搜索频道")
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("直播")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if store.liveSources.count > 1 {
                        Menu {
                            ForEach(store.liveSources) { s in
                                Button(s.name) {
                                    selectedSourceID = s.id
                                    Task { await reload() }
                                }
                            }
                        } label: {
                            Label(source?.name ?? "选源", systemImage: "antenna.radiowaves.left.and.right")
                                .foregroundColor(Theme.secondary)
                        }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task {
            if channels.isEmpty { await reload() }
        }
    }

    private func reload() async {
        guard let source = source else { return }
        loading = true; errorText = nil
        do {
            channels = try await LiveService.fetch(urlString: source.url)
            if channels.isEmpty { errorText = "没有解析到频道，请检查直播源地址" }
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
            channels = []
        }
        loading = false
    }
}

// MARK: - 播放器（记录观看历史与进度）

struct PlayerView: View {
    var title: String
    var urlString: String
    var record: WatchRecord? = nil
    @EnvironmentObject var history: HistoryStore
    @State private var player: AVPlayer?
    @State private var timeObserver: Any?

    var body: some View {
        VStack {
            if let player = player {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("播放地址无效").foregroundColor(Theme.secondary)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { start() }
        .onDisappear { stop() }
    }

    private func start() {
        guard player == nil, let url = URL(string: urlString) else { return }
        let p = AVPlayer(url: url)
        player = p
        if let record = record {
            history.upsert(record)
            // 续播：跳到上次位置（接近结尾则从头）
            if record.position > 5,
               record.duration == 0 || record.position < record.duration - 10 {
                p.seek(to: CMTime(seconds: record.position, preferredTimescale: 600))
            }
            let recordID = record.id
            timeObserver = p.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 5, preferredTimescale: 600),
                queue: .main) { [weak history] time in
                guard let history = history else { return }
                let duration = p.currentItem?.duration.seconds ?? 0
                history.updateProgress(id: recordID,
                                       position: time.seconds,
                                       duration: duration.isFinite ? duration : 0)
            }
        }
        p.play()
    }

    private func stop() {
        if let player = player {
            if let record = record {
                let duration = player.currentItem?.duration.seconds ?? 0
                history.updateProgress(id: record.id,
                                       position: player.currentTime().seconds,
                                       duration: duration.isFinite ? duration : 0)
            }
            if let observer = timeObserver {
                player.removeTimeObserver(observer)
                timeObserver = nil
            }
            player.pause()
        }
    }
}

// MARK: - 设置（源管理）

struct SettingsView: View {
    @EnvironmentObject var store: SourceStore
    @State private var showingAdd = false

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("我的源").foregroundColor(Theme.secondary)) {
                    if store.sources.isEmpty {
                        Text("还没有添加源").foregroundColor(Theme.secondary)
                            .listRowBackground(Theme.card)
                    }
                    ForEach(store.sources) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(source.name).foregroundColor(.white)
                                Spacer()
                                Text(source.type.rawValue).font(.caption)
                                    .foregroundColor(Theme.accent)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.16)).cornerRadius(6)
                            }
                            Text(source.url).font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                        }
                        .listRowBackground(Theme.card)
                    }
                    .onDelete { offsets in store.delete(at: offsets) }
                }
                Section {
                    Button {
                        showingAdd = true
                    } label: {
                        Label("添加源", systemImage: "plus.circle.fill")
                            .foregroundColor(Theme.accent)
                    }
                    .listRowBackground(Theme.card)
                }
                Section(header: Text("关于").foregroundColor(Theme.secondary),
                        footer: Text("CatTV iOS 版不内置任何片源，所有内容来自你自己添加的源。请只添加你有权使用的源。")
                            .foregroundColor(Theme.secondary)) {
                    HStack {
                        Text("版本").foregroundColor(.white)
                        Spacer()
                        Text("1.2.0").foregroundColor(Theme.secondary)
                    }
                    .listRowBackground(Theme.card)
                }
            }
            .listStyle(.insetGrouped)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
            .sheet(isPresented: $showingAdd) {
                AddSourceView()
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct AddSourceView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var name = ""
    @State private var url = ""
    @State private var type: SourceType = .tvbox
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("源类型")) {
                    Picker("类型", selection: $type) {
                        ForEach(SourceType.allCases) { t in Text(t.rawValue).tag(t) }
                    }.pickerStyle(.segmented)
                }
                if type == .tvbox {
                    Section(header: Text("TVBox / FongMi JSON 接口"),
                            footer: Text("粘贴配置 URL 或 JSON 文本。导入后自动拉起站点：type=1 苹果CMS 站点可选，首页显示分类和主页推荐；lives 直播导入直播页；JS/JAR 站点 iOS 不支持，会跳过并计数。")) {
                        TextEditor(text: $url).frame(minHeight: 110)
                            .autocapitalization(.none).disableAutocorrection(true)
                        Button(importing ? "导入中…" : "导入配置") {
                            Task { await importTVBox() }
                        }.disabled(importing || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let message = message {
                            Text(message).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                } else {
                    Section(header: Text("源信息"),
                            footer: Text(type == .cms
                                ? "填苹果CMS JSON API 地址，例如 https://example.com/api.php/provide/vod/"
                                : "填 M3U 直播列表地址，例如 https://example.com/live.m3u")) {
                        TextField("名称（例如：我的源）", text: $name)
                        TextField("地址 https://…", text: $url)
                            .autocapitalization(.none)
                            .keyboardType(.URL)
                            .disableAutocorrection(true)
                    }
                }
            }
            .navigationTitle("添加源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if type != .tvbox {
                        Button("保存") {
                            store.add(name: name, url: url, type: type)
                            presentationMode.wrappedValue.dismiss()
                        }.disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func importTVBox() async {
        importing = true; message = nil
        do {
            let result = try await TVBoxService.load(input: url)
            let addedCMS = store.addImported(result.cmsSites)
            let addedLive = store.addImported(result.liveSources)
            message = "导入完成：新增 \(addedCMS) 个 CMS 站点、\(addedLive) 个直播源；共 \(result.totalSites) 个站点，跳过 \(result.skipped) 个 JS/JAR/XML 站点。到首页右上角切换站点，分类和主页推荐会自动加载。"
        } catch {
            message = "导入失败：\(error.localizedDescription)，请检查配置地址或 JSON 文本。"
        }
        importing = false
    }
}
