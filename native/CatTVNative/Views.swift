import SwiftUI

// MARK: - 导航：iPhone 底部悬浮胶囊 Dock / iPad 顶部胶囊 TabBar

enum AppTab: String, CaseIterable, Identifiable {
    case home, search, library, live, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "主页"
        case .search: return "搜索"
        case .library: return "我的"
        case .live: return "直播"
        case .settings: return "设置"
        }
    }
    var icon: String {
        switch self {
        case .home: return "house"
        case .search: return "magnifyingglass"
        case .library: return "person.crop.circle"
        case .live: return "play.tv"
        case .settings: return "gearshape"
        }
    }
}

struct ContentView: View {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var tab: AppTab = .home
    private var isPad: Bool { hSizeClass == .regular }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            Group {
                switch tab {
                case .home:
                    NavigationView { HomeView(openSettings: { tab = .settings }) }
                        .navigationViewStyle(.stack)
                case .search:
                    NavigationView { SearchView() }
                        .navigationViewStyle(.stack)
                case .library:
                    NavigationView { LibraryView() }
                        .navigationViewStyle(.stack)
                case .live:
                    NavigationView { LiveView(openSettings: { tab = .settings }) }
                        .navigationViewStyle(.stack)
                case .settings:
                    NavigationView { SettingsView() }
                        .navigationViewStyle(.stack)
                }
            }
        }
        .safeAreaInset(edge: isPad ? .top : .bottom, spacing: 0) {
            if isPad { PadTopTabBar(tab: $tab) } else { FloatingDock(tab: $tab) }
        }
        .foregroundColor(Theme.textPrimary)
    }
}

/// iPhone：底部悬浮胶囊 Dock
struct FloatingDock: View {
    @Binding var tab: AppTab
    private let dockTabs: [AppTab] = [.home, .live, .library, .settings]
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(dockTabs) { item in
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { tab = item }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab == item ? selectedIcon(item) : item.icon)
                                .font(.system(size: 18, weight: .medium))
                            if tab == item {
                                Text(item.title).font(.system(size: 13, weight: .semibold))
                            }
                        }
                        .foregroundColor(tab == item ? Theme.primaryForeground : Theme.textSecondary)
                        .padding(.horizontal, tab == item ? 16 : 14)
                        .frame(height: 48)
                        .background(Capsule().fill(tab == item ? Theme.primaryFill : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(5)
            .background(Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().stroke(Theme.stroke, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 18, y: 6))
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { tab = .search }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(tab == .search ? Theme.primaryForeground : Theme.textPrimary)
                    .frame(width: 58, height: 58)
                    .background(Circle().fill(tab == .search ? AnyShapeStyle(Theme.primaryFill) : AnyShapeStyle(.ultraThinMaterial))
                        .overlay(Circle().stroke(Theme.stroke, lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.18), radius: 18, y: 6))
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 8).padding(.top, 4)
    }
    private func selectedIcon(_ item: AppTab) -> String {
        switch item {
        case .home: return "house.fill"
        case .live: return "play.tv.fill"
        case .library: return "person.crop.circle.fill"
        case .settings: return "gearshape.fill"
        case .search: return "magnifyingglass"
        }
    }
}

/// iPad：顶部品牌 + 胶囊 TabBar
struct PadTopTabBar: View {
    @Binding var tab: AppTab
    var body: some View {
        HStack(spacing: Theme.spacingMD) {
            HStack(spacing: 8) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 20)).foregroundColor(Theme.accent)
                Text("CatTV").font(.title3.bold()).foregroundColor(Theme.textPrimary)
            }
            Spacer()
            HStack(spacing: 2) {
                ForEach([AppTab.home, .live, .library, .settings, .search]) { item in
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { tab = item }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: item.icon).font(.system(size: 14, weight: .semibold))
                            Text(item.title).font(.subheadline.weight(.medium))
                        }
                        .foregroundColor(tab == item ? Theme.primaryForeground : Theme.textSecondary)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Capsule().fill(tab == item ? Theme.primaryFill : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(5)
            .background(
                Capsule().fill(.ultraThinMaterial)
                    .overlay(Capsule().stroke(Theme.stroke, lineWidth: 0.5))
            )
        }
        .padding(.horizontal, Theme.spacingXL)
        .padding(.vertical, 10)
        .background(Theme.background.opacity(0.92))
    }
}

// MARK: - 通用小组件（液态玻璃小按钮，无大按钮）

struct PageHeader: View {
    let title: String
    var subtitle: String = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 32, weight: .bold)).foregroundColor(Theme.textPrimary)
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundColor(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SectionHeader: View {
    let title: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        HStack {
            Text(title).font(.system(size: 20, weight: .bold)).foregroundColor(Theme.textPrimary)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.caption.weight(.medium))
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glass(cornerRadius: 14)
                    .buttonStyle(.plain)
            }
        }
    }
}

struct Chip: View {
    let title: String
    var icon: String? = nil
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
            }
            .foregroundColor(selected ? Theme.primaryForeground : Theme.textSecondary)
            .padding(.horizontal, 13).padding(.vertical, 7)
            .background(
                Capsule().fill(selected ? Theme.primaryFill : Theme.subtleFill)
                    .overlay(Capsule().stroke(selected ? Color.clear : Theme.separator, lineWidth: 0.5))
            )
        }
        .buttonStyle(.plain)
    }
}

struct EmptyState: View {
    let icon: String
    let title: String
    var message: String = ""
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 34)).foregroundColor(Theme.textTertiary)
            Text(title).font(.headline).foregroundColor(Theme.textPrimary)
            if !message.isEmpty {
                Text(message).font(.subheadline).foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.caption.weight(.semibold)).foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(Theme.accent.opacity(0.9)))
                    .buttonStyle(.plain)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, Theme.spacingLG)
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
                    Theme.cardElevated
                    Image(systemName: "film").foregroundColor(Theme.textTertiary)
                }
            }
        }
    }
}

/// 海报卡：2:3 海报 + 备注/评分角标 + 标题 + 元信息
struct PosterCard: View {
    let name: String
    let pic: String
    var remarks: String = ""
    var meta: String = ""
    var score: String = ""
    var sourceName: String = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: pic)
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    if !remarks.isEmpty {
                        Text(remarks).font(.system(size: 10, weight: .medium))
                            .foregroundColor(.white).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if !score.isEmpty, score != "0" {
                        Text(score).font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .padding(6)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous)
                        .stroke(Theme.separator, lineWidth: 0.5)
                )
            Text(name).font(.system(size: 14.5, weight: .semibold))
                .foregroundColor(Theme.textPrimary).lineLimit(1)
            if !meta.isEmpty || !sourceName.isEmpty {
                HStack(spacing: 6) {
                    if !meta.isEmpty {
                        Text(meta).font(.caption).foregroundColor(Theme.textSecondary).lineLimit(1)
                    }
                    if !sourceName.isEmpty {
                        Text(sourceName).font(.caption2).foregroundColor(Theme.accent).lineLimit(1)
                    }
                }
            }
        }
    }
}

extension VodItem {
    var posterMeta: String {
        [year, typeName].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// 海报墙列：按宽度自适应（iPhone 约 3 列，iPad 更多）
func posterColumns(isPad: Bool) -> [GridItem] {
    [GridItem(.adaptive(minimum: isPad ? 150 : 104, maximum: isPad ? 190 : 140), spacing: 12)]
}

func pagePadding(isPad: Bool) -> CGFloat { isPad ? Theme.spacingXL : Theme.spacingMD }

// MARK: - 播放上下文构造（继续观看 / 直播复用 PlayerView）

struct PlayContext: Identifiable {
    let id = UUID()
    var item: VodItem
    var groups: [PlayGroup]
    var groupIndex: Int
    var episodeIndex: Int
    /// 续播位置（秒）；播放器侧接入后生效
    var resume: Double = 0
}

func blankVod(id: String, name: String, pic: String, remarks: String = "",
              year: String = "", typeName: String = "",
              sourceName: String = "", sourceURL: String = "") -> VodItem {
    VodItem(id: id, name: name, pic: pic, remarks: remarks, year: year, area: "",
            actor: "", director: "", content: "", typeName: typeName,
            playFrom: "", playURL: "", sourceName: sourceName, sourceURL: sourceURL)
}

extension WatchRecord {
    var playContext: PlayContext {
        PlayContext(
            item: blankVod(id: vodID, name: name, pic: pic, remarks: remarks,
                           sourceName: sourceName, sourceURL: sourceURL),
            groups: [PlayGroup(name: sourceName.isEmpty ? "继续观看" : sourceName,
                               episodes: [Episode(name: episodeName, url: episodeURL)])],
            groupIndex: 0, episodeIndex: 0, resume: position)
    }
    var progress: Double {
        duration > 0 ? min(max(position / duration, 0), 1) : 0
    }
}

extension FavoriteItem {
    var vodItem: VodItem {
        blankVod(id: vodID, name: name, pic: pic, remarks: remarks, year: year,
                 typeName: typeName, sourceName: sourceName, sourceURL: sourceURL)
    }
}

// MARK: - 首页：继续观看 + 分类胶囊 + 海报墙

struct HomeView: View {
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    var openSettings: () -> Void = {}
    @State private var items: [VodItem] = []
    @State private var categories: [CMSCategory] = []
    @State private var categoryID: String? = nil
    @State private var page = 1
    @State private var pageCount = 1
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorText = ""
    @State private var playing: PlayContext? = nil
    @State private var heroIndex = 0
    private var isPad: Bool { hSizeClass == .regular }
    private var heroItems: [VodItem] { Array(items.prefix(6)) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                if !heroItems.isEmpty && categoryID == nil { heroCarousel }
                HStack(alignment: .center) {
                    PageHeader(title: "CatTV", subtitle: store.currentCMS?.name ?? "还没有影视源")
                    if store.cmsSources.count > 1 {
                        Menu {
                            ForEach(store.cmsSources) { source in
                                Button {
                                    store.selectCMS(source)
                                } label: {
                                    if store.currentCMS?.id == source.id {
                                        Label(source.name, systemImage: "checkmark")
                                    } else {
                                        Text(source.name)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "server.rack").font(.system(size: 11, weight: .semibold))
                                Text("换源").font(.caption.weight(.medium))
                            }
                            .foregroundColor(Theme.textSecondary)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .glass(cornerRadius: 16)
                        }
                    }
                }

                if !history.records.isEmpty {
                    SectionHeader(title: "继续观看", actionTitle: "清空") { history.clear() }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(history.records.prefix(12)) { record in
                                ContinueCard(record: record)
                                    .onTapGesture { playing = record.playContext }
                                    .contextMenu {
                                        Button(role: .destructive) { history.remove(record) } label: {
                                            Label("删除记录", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }


                if items.count > 6 && categoryID == nil {
                    SectionHeader(title: "热播排行")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(Array(items.prefix(10).enumerated()), id: \.offset) { index, item in
                                NavigationLink(destination: DetailView(item: item)) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ZStack(alignment: .bottomLeading) {
                                            PosterImage(url: item.pic)
                                                .frame(width: 108, height: 162)
                                                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous))
                                            Text("\(index + 1)")
                                                .font(.system(size: 34, weight: .heavy, design: .rounded))
                                                .foregroundColor(.white)
                                                .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
                                                .padding(.leading, 6).padding(.bottom, 2)
                                        }
                                        Text(item.name).font(.system(size: 14.5, weight: .semibold))
                                            .foregroundColor(Theme.textPrimary).lineLimit(1)
                                        Text(item.posterMeta).font(.system(size: 12.5))
                                            .foregroundColor(Theme.textSecondary).lineLimit(1)
                                    }
                                    .frame(width: 108)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                if !categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Chip(title: "全部", selected: categoryID == nil) {
                                categoryID = nil
                                Task { await load(reset: true) }
                            }
                            ForEach(categories) { cat in
                                Chip(title: cat.name, selected: categoryID == cat.id) {
                                    categoryID = cat.id
                                    Task { await load(reset: true) }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                if loading && items.isEmpty {
                    ProgressView().tint(Theme.accent)
                        .frame(maxWidth: .infinity).padding(.top, 48)
                } else if store.cmsSources.isEmpty {
                    EmptyState(icon: "tray", title: "还没有影视源",
                               message: "到设置里粘贴 CMS / TVBox 配置导入",
                               actionTitle: "去设置导入", action: openSettings)
                } else if !errorText.isEmpty && items.isEmpty {
                    EmptyState(icon: "wifi.exclamationmark", title: errorText,
                               actionTitle: "重试") { Task { await load(reset: true) } }
                } else if items.isEmpty {
                    EmptyState(icon: "film", title: "这个分类暂时没有内容")
                } else {
                    LazyVGrid(columns: posterColumns(isPad: isPad), spacing: 16) {
                        ForEach(items) { item in
                            NavigationLink(destination: DetailView(item: item)) {
                                PosterCard(name: item.name, pic: item.pic,
                                           remarks: item.remarks, meta: item.posterMeta,
                                           score: item.score)
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if item.id == items.last?.id { Task { await loadMore() } }
                            }
                        }
                    }
                    if loadingMore {
                        ProgressView().tint(Theme.accent)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                }
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .task { if items.isEmpty { await load(reset: true) } }
        .refreshable { await load(reset: true) }
        .onChange(of: store.selectedCMSID) { _ in
            categoryID = nil
            Task { await load(reset: true) }
        }
        .fullScreenCover(item: $playing) { context in
            PlayerView(context: context)
        }
    }


    private var heroCarousel: some View {
        GeometryReader { geo in
            TabView(selection: $heroIndex) {
                ForEach(Array(heroItems.enumerated()), id: \.offset) { index, item in
                    NavigationLink(destination: DetailView(item: item)) {
                        ZStack(alignment: .bottomLeading) {
                            PosterImage(url: item.pic)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                            LinearGradient(colors: [.black.opacity(0.35), .clear, .clear,
                                                    .black.opacity(0.45), Theme.background],
                                           startPoint: .top, endPoint: .bottom)
                            VStack(alignment: .leading, spacing: 10) {
                                if !item.score.isEmpty, item.score != "0" {
                                    HStack(spacing: 5) {
                                        Image(systemName: "star.fill").font(.system(size: 11))
                                        Text(item.score).font(.system(size: 13, weight: .bold, design: .rounded))
                                    }
                                    .foregroundColor(Theme.ratingGold)
                                }
                                Text(item.name)
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundColor(.white).lineLimit(2)
                                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
                                HStack(spacing: 6) {
                                    ForEach([item.typeName, item.area, item.year, item.remarks]
                                                .filter { !$0.isEmpty }, id: \.self) { tag in
                                        Text(tag).font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 9).padding(.vertical, 4)
                                            .background(Capsule().fill(Color.white.opacity(0.18))
                                                .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5)))
                                    }
                                }
                                if !item.content.isEmpty {
                                    Text(item.content).font(.system(size: 13))
                                        .foregroundColor(.white.opacity(0.85)).lineLimit(2)
                                }
                                HStack(spacing: 10) {
                                    Label("播放", systemImage: "play.fill")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 22).padding(.vertical, 11)
                                        .background(Capsule().fill(Color.white))
                                    Label("详情", systemImage: "info.circle")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 20).padding(.vertical, 11)
                                        .background(Capsule().fill(Color.white.opacity(0.18))
                                            .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5)))
                                }
                                .padding(.top, 4)
                            }
                            .padding(.horizontal, pagePadding(isPad: isPad))
                            .padding(.bottom, 34)
                        }
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .overlay(alignment: .bottom) {
                HStack(spacing: 6) {
                    ForEach(heroItems.indices, id: \.self) { i in
                        Capsule().fill(i == heroIndex ? Color.white : Color.white.opacity(0.4))
                            .frame(width: i == heroIndex ? 18 : 6, height: 6)
                    }
                }
                .padding(.bottom, 14)
            }
        }
        .frame(height: isPad ? 540 : min(max(UIScreen.main.bounds.height * 0.76, 560), 710))
        .padding(.horizontal, -pagePadding(isPad: isPad))
        .padding(.top, -Theme.spacingSM)
    }

    private func load(reset: Bool) async {
        guard let source = store.currentCMS else { return }
        if reset { page = 1 }
        loading = items.isEmpty || reset
        errorText = ""
        do {
            let result = try await CMSService.fetch(base: source.url, page: 1,
                                                    categoryID: categoryID, keyword: nil)
            categories = result.categories
            pageCount = result.pageCount
            items = result.items.map { item in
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

    private func loadMore() async {
        guard !loadingMore, !loading, page < pageCount,
              let source = store.currentCMS else { return }
        loadingMore = true
        let next = page + 1
        if let result = try? await CMSService.fetch(base: source.url, page: next,
                                                    categoryID: categoryID, keyword: nil),
           !result.items.isEmpty {
            page = next
            let existing = Set(items.map { $0.id })
            items.append(contentsOf: result.items.compactMap { item in
                guard !existing.contains(item.id) else { return nil }
                var item = item
                item.sourceName = source.name
                item.sourceURL = source.url
                return item
            })
        }
        loadingMore = false
    }
}

struct ContinueCard: View {
    let record: WatchRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: record.pic)
                .frame(width: 148, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous))
                .overlay(alignment: .center) {
                    Image(systemName: "play.fill").font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.black.opacity(0.45)))
                }
                .overlay(alignment: .bottom) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.25))
                            Rectangle().fill(Theme.accent)
                                .frame(width: geo.size.width * CGFloat(record.progress))
                        }
                    }
                    .frame(height: 3)
                    .clipShape(Capsule())
                    .padding(.horizontal, 8).padding(.bottom, 6)
                }
            Text(record.name).font(.caption.weight(.medium))
                .foregroundColor(Theme.textPrimary).lineLimit(1)
            Text(record.episodeName).font(.caption2)
                .foregroundColor(Theme.textSecondary).lineLimit(1)
        }
        .frame(width: 148)
        .contentShape(Rectangle())
    }
}

// MARK: - 搜索（聚合多源 + 搜索记录）

struct SearchView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var keyword = ""
    @State private var results: [VodItem] = []
    @State private var searching = false
    @State private var searched = false
    @State private var recent: [String] = UserDefaults.standard
        .stringArray(forKey: "cattvnative.searchHistory.v1") ?? []
    private var isPad: Bool { hSizeClass == .regular }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                PageHeader(title: "搜索",
                           subtitle: store.cmsSources.isEmpty ? "还没有影视源" : "在 \(store.cmsSources.count) 个源里一起找")
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(Theme.textSecondary)
                    TextField("片名 / 演员 / 导演", text: $keyword)
                        .foregroundColor(Theme.textPrimary)
                        .autocapitalization(.none).disableAutocorrection(true)
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                    if !keyword.isEmpty {
                        Button { keyword = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundColor(Theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    Button("搜索") { Task { await search() } }
                        .font(.caption.weight(.semibold)).foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Capsule().fill(Theme.accent.opacity(0.9)))
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .glass(cornerRadius: 22)

                if searching {
                    ProgressView().tint(Theme.accent)
                        .frame(maxWidth: .infinity).padding(.top, 48)
                } else if !results.isEmpty {
                    Text("找到 \(results.count) 个结果").font(.caption)
                        .foregroundColor(Theme.textSecondary)
                    LazyVGrid(columns: posterColumns(isPad: isPad), spacing: 16) {
                        ForEach(results) { item in
                            NavigationLink(destination: DetailView(item: item)) {
                                PosterCard(name: item.name, pic: item.pic,
                                           remarks: item.remarks, meta: item.posterMeta,
                                           score: item.score, sourceName: item.sourceName)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if searched {
                    EmptyState(icon: "magnifyingglass", title: "没有找到",
                               message: "换个片名试试，或到设置里多导入几个源")
                } else if !recent.isEmpty {
                    SectionHeader(title: "最近搜索", actionTitle: "清空") {
                        recent = []
                        UserDefaults.standard.removeObject(forKey: "cattvnative.searchHistory.v1")
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)],
                              alignment: .leading, spacing: 8) {
                        ForEach(recent, id: \.self) { word in
                            Chip(title: word, icon: "clock", selected: false) {
                                keyword = word
                                Task { await search() }
                            }
                        }
                    }
                } else {
                    EmptyState(icon: "magnifyingglass", title: "搜你想看的",
                               message: "会同时在所有影视源里查找")
                }
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarHidden(true)
    }

    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searching = true
        searched = true
        results = await AggregateSearch.search(keyword: kw, sources: store.cmsSources)
        searching = false
        recent.removeAll { $0 == kw }
        recent.insert(kw, at: 0)
        recent = Array(recent.prefix(12))
        UserDefaults.standard.set(recent, forKey: "cattvnative.searchHistory.v1")
    }
}

// MARK: - 详情：左海报右信息 + 线路胶囊 + 选集网格 + 收藏

struct DetailView: View {
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State var item: VodItem
    @State private var groupIndex = 0
    @State private var playing: PlayContext? = nil
    @State private var loadingDetail = false
    private var isPad: Bool { hSizeClass == .regular }

    private var groups: [PlayGroup] { CMSService.playGroups(from: item) }
    private var rawID: String {
        item.id.hasPrefix(item.sourceURL + "|")
            ? String(item.id.dropFirst(item.sourceURL.count + 1)) : item.id
    }
    private var favoriteID: String { item.sourceURL + "|" + rawID }
    private var isFavorite: Bool { favorites.contains(id: favoriteID) }
    private var watchRecord: WatchRecord? {
        history.records.first {
            $0.sourceURL == item.sourceURL && ($0.vodID == rawID || $0.name == item.name)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                ZStack(alignment: .bottom) {
                    PosterImage(url: item.pic)
                        .frame(height: isPad ? 380 : 300)
                        .frame(maxWidth: .infinity)
                        .clipped()
                    LinearGradient(colors: [.clear, Theme.background],
                                   startPoint: .center, endPoint: .bottom)
                        .frame(height: isPad ? 380 : 300)
                }
                .padding(.horizontal, -pagePadding(isPad: isPad))
                .padding(.top, -Theme.spacingSM)
                header
                if !item.content.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("简介").font(.headline).foregroundColor(Theme.textPrimary)
                        Text(item.content).font(.subheadline)
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Theme.spacingMD)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardBackground()
                }
                episodesSection
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playing) { context in
            PlayerView(context: context)
        }
        .task { await loadDetail() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            PosterImage(url: item.pic)
                .frame(width: isPad ? 176 : 122)
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous)
                    .stroke(Theme.separator, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
            VStack(alignment: .leading, spacing: 7) {
                Text(item.name).font(.system(size: 24, weight: .bold)).foregroundColor(Theme.textPrimary)
                metaLine([item.year, item.area, item.typeName, item.lang,
                          item.duration.isEmpty ? "" : item.duration])
                if !item.score.isEmpty, item.score != "0" {
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill").font(.system(size: 11))
                        Text(item.score).font(.caption.weight(.bold))
                    }
                    .foregroundColor(Theme.ratingGold)
                }
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption).foregroundColor(Theme.textSecondary)
                }
                if !item.actor.isEmpty {
                    Text("主演：\(item.actor)").font(.caption)
                        .foregroundColor(Theme.textSecondary).lineLimit(2)
                }
                if !item.director.isEmpty {
                    Text("导演：\(item.director)").font(.caption)
                        .foregroundColor(Theme.textSecondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if let record = watchRecord {
                        Button {
                            playing = record.playContext
                        } label: {
                            Label("续播 \(record.episodeName)", systemImage: "play.fill")
                                .font(.caption.weight(.semibold)).lineLimit(1)
                        }
                        .foregroundColor(Theme.primaryForeground)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Capsule().fill(Theme.primaryFill))
                        .buttonStyle(.plain)
                    } else if let first = groups.first, !first.episodes.isEmpty {
                        Button {
                            playing = PlayContext(item: item, groups: groups,
                                                  groupIndex: 0, episodeIndex: 0)
                        } label: {
                            Label("播放", systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(Theme.primaryForeground)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Capsule().fill(Theme.primaryFill))
                        .buttonStyle(.plain)
                    }
                    Button {
                        favorites.toggle(FavoriteItem(
                            id: favoriteID, vodID: rawID, name: item.name, pic: item.pic,
                            remarks: item.remarks, year: item.year, typeName: item.typeName,
                            sourceName: item.sourceName, sourceURL: item.sourceURL,
                            addedAt: Date()))
                    } label: {
                        Label(isFavorite ? "已收藏" : "收藏",
                              systemImage: isFavorite ? "heart.fill" : "heart")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundColor(isFavorite ? Theme.accent : Theme.textSecondary)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .glass(cornerRadius: 18)
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
                if !item.sourceName.isEmpty {
                    Text(item.sourceName).font(.caption2).foregroundColor(Theme.textSecondary)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .glass(cornerRadius: 12)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var episodesSection: some View {
        if loadingDetail && groups.isEmpty {
            ProgressView().tint(Theme.accent)
                .frame(maxWidth: .infinity).padding(.vertical, 32)
        } else if groups.isEmpty {
            EmptyState(icon: "play.slash", title: "这个源没有可播放线路",
                       message: "换个源搜一下同名片试试")
        } else {
            let safeIndex = min(groupIndex, groups.count - 1)
            let episodes = groups[safeIndex].episodes
            VStack(alignment: .leading, spacing: Theme.spacingSM) {
                SectionHeader(title: "选集")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                            Chip(title: group.name, selected: safeIndex == index) {
                                groupIndex = index
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Text("共 \(episodes.count) 集").font(.caption)
                    .foregroundColor(Theme.textSecondary)
                LazyVGrid(columns: episodeColumns, spacing: 10) {
                    ForEach(Array(episodes.enumerated()), id: \.offset) { index, episode in
                        let isCurrent = watchRecord?.episodeURL == episode.url
                        Button {
                            playing = PlayContext(item: item, groups: groups,
                                                  groupIndex: safeIndex, episodeIndex: index)
                        } label: {
                            HStack(spacing: 4) {
                                if isCurrent {
                                    Image(systemName: "play.fill").font(.system(size: 9))
                                }
                                Text(episode.name).font(.caption.weight(.medium)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10).padding(.horizontal, 4)
                        }
                        .foregroundColor(isCurrent ? Theme.primaryForeground : Theme.textPrimary)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isCurrent ? Theme.primaryFill : Theme.card)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.separator, lineWidth: 0.5))
                        )
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var episodeColumns: [GridItem] {
        [GridItem(.adaptive(minimum: isPad ? 96 : 72), spacing: 10)]
    }

    private func metaLine(_ parts: [String]) -> some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.caption).foregroundColor(Theme.textSecondary)
    }

    private func loadDetail() async {
        guard item.playURL.isEmpty, !item.sourceURL.isEmpty else { return }
        loadingDetail = true
        if let detail = try? await CMSService.fetchDetail(base: item.sourceURL, id: rawID) {
            var merged = detail
            merged.sourceName = item.sourceName
            merged.sourceURL = item.sourceURL
            // 详情接口偶尔缺图/缺简介时保留列表里已有的
            if merged.pic.isEmpty { merged.pic = item.pic }
            if merged.content.isEmpty { merged.content = item.content }
            item = merged
        }
        loadingDetail = false
    }
}

// MARK: - 片库：收藏 / 历史（无删除叉，长按删除，历史可清空）

struct LibraryView: View {
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var segment = 0   // 0 收藏 1 历史
    @State private var playing: PlayContext? = nil
    private var isPad: Bool { hSizeClass == .regular }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                PageHeader(title: "我的",
                           subtitle: "收藏 \(favorites.items.count) · 历史 \(history.records.count)")
                HStack(spacing: 8) {
                    Chip(title: "收藏", icon: "heart.fill", selected: segment == 0) { segment = 0 }
                    Chip(title: "历史", icon: "clock.fill", selected: segment == 1) { segment = 1 }
                    Spacer()
                    if segment == 1 && !history.records.isEmpty {
                        Button("清空历史") { history.clear() }
                            .font(.caption.weight(.medium))
                            .foregroundColor(Theme.textSecondary)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .glass(cornerRadius: 16)
                            .buttonStyle(.plain)
                    }
                }
                if segment == 0 { favoritesGrid } else { historyGrid }
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .fullScreenCover(item: $playing) { context in
            PlayerView(context: context)
        }
    }

    @ViewBuilder
    private var favoritesGrid: some View {
        if favorites.items.isEmpty {
            EmptyState(icon: "heart", title: "还没有收藏",
                       message: "在详情页点「收藏」，就会出现在这里")
        } else {
            LazyVGrid(columns: posterColumns(isPad: isPad), spacing: 16) {
                ForEach(favorites.items) { fav in
                    NavigationLink(destination: DetailView(item: fav.vodItem)) {
                        PosterCard(name: fav.name, pic: fav.pic, remarks: fav.remarks,
                                   meta: [fav.year, fav.typeName]
                                       .filter { !$0.isEmpty }.joined(separator: " · "),
                                   sourceName: fav.sourceName)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { favorites.remove(fav) } label: {
                            Label("取消收藏", systemImage: "heart.slash")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var historyGrid: some View {
        if history.records.isEmpty {
            EmptyState(icon: "clock", title: "还没有观看历史",
                       message: "看过的片会自动记在这里，点一下就能续播")
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: isPad ? 220 : 160), spacing: 12)],
                      spacing: 12) {
                ForEach(history.records) { record in
                    HistoryCard(record: record)
                        .onTapGesture { playing = record.playContext }
                        .contextMenu {
                            Button { playing = record.playContext } label: {
                                Label("续播", systemImage: "play.fill")
                            }
                            Button(role: .destructive) { history.remove(record) } label: {
                                Label("删除记录", systemImage: "trash")
                            }
                        }
                }
            }
        }
    }
}

struct HistoryCard: View {
    let record: WatchRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: record.pic)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusPoster, style: .continuous))
                .overlay(alignment: .bottom) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.25))
                            Rectangle().fill(Theme.accent)
                                .frame(width: geo.size.width * CGFloat(record.progress))
                        }
                    }
                    .frame(height: 3)
                    .clipShape(Capsule())
                    .padding(.horizontal, 8).padding(.bottom, 6)
                }
            Text(record.name).font(.subheadline.weight(.medium))
                .foregroundColor(Theme.textPrimary).lineLimit(1)
            HStack(spacing: 6) {
                Text(record.episodeName).font(.caption)
                    .foregroundColor(Theme.textSecondary).lineLimit(1)
                if record.duration > 0 {
                    Text("已看 \(Int(record.progress * 100))%").font(.caption2)
                        .foregroundColor(Theme.accent)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - 直播：M3U 频道列表 + 分组 + 播放（复用 LiveService 解析）

struct LiveView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    var openSettings: () -> Void = {}
    @State private var channels: [LiveChannel] = []
    @State private var group: String? = nil
    @State private var keyword = ""
    @State private var loading = false
    @State private var errorText = ""
    @State private var playing: PlayContext? = nil
    private var isPad: Bool { hSizeClass == .regular }

    private var groups: [String] {
        var seen: [String] = []
        for ch in channels where !seen.contains(ch.group) { seen.append(ch.group) }
        return seen
    }
    private var visible: [LiveChannel] {
        channels.filter { ch in
            (group == nil || ch.group == group) &&
            (keyword.isEmpty || ch.name.localizedCaseInsensitiveContains(keyword))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                PageHeader(title: "直播",
                           subtitle: store.currentLive.map { "\($0.name) · \(channels.count) 个频道" }
                               ?? "还没有直播源")
                if store.liveSources.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.liveSources) { source in
                                Chip(title: source.name, icon: "antenna.radiowaves.left.and.right",
                                     selected: store.currentLive?.id == source.id) {
                                    store.selectLive(source)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                if loading && channels.isEmpty {
                    ProgressView().tint(Theme.accent)
                        .frame(maxWidth: .infinity).padding(.top, 48)
                } else if store.liveSources.isEmpty {
                    EmptyState(icon: "antenna.radiowaves.left.and.right",
                               title: "还没有直播源",
                               message: "导入 TVBox 配置会自动带直播源，也可以在设置里手动添加 M3U 地址",
                               actionTitle: "去设置导入", action: openSettings)
                } else if !errorText.isEmpty && channels.isEmpty {
                    EmptyState(icon: "wifi.exclamationmark", title: errorText,
                               actionTitle: "重试") { Task { await load() } }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundColor(Theme.textSecondary)
                        TextField("搜频道", text: $keyword)
                            .foregroundColor(Theme.textPrimary)
                            .autocapitalization(.none).disableAutocorrection(true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .glass(cornerRadius: 22)

                    if groups.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                Chip(title: "全部", selected: group == nil) { group = nil }
                                ForEach(groups, id: \.self) { name in
                                    Chip(title: name, selected: group == name) { group = name }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    if visible.isEmpty {
                        EmptyState(icon: "tv.slash", title: "没有符合的频道")
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: isPad ? 300 : 270), spacing: 10)],
                                  spacing: 10) {
                            ForEach(visible) { channel in
                                ChannelRow(channel: channel)
                                    .onTapGesture { playing = playContext(for: channel) }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .task { if channels.isEmpty { await load() } }
        .refreshable { await load() }
        .onChange(of: store.selectedLiveID) { _ in
            group = nil
            Task { await load() }
        }
        .fullScreenCover(item: $playing) { context in
            PlayerView(context: context)
        }
    }

    private func playContext(for channel: LiveChannel) -> PlayContext {
        // 多线路频道：每条线路一个「集」，播放失败可在播放器里换线路
        let episodes = channel.allURLs.enumerated().map { index, url in
            Episode(name: channel.allURLs.count > 1 ? "线路\(index + 1)" : channel.name, url: url)
        }
        return PlayContext(
            item: blankVod(id: channel.id, name: channel.name, pic: channel.logo,
                           remarks: channel.group, typeName: "直播",
                           sourceName: store.currentLive?.name ?? "",
                           sourceURL: store.currentLive?.url ?? ""),
            groups: [PlayGroup(name: channel.group, episodes: episodes)],
            groupIndex: 0, episodeIndex: 0)
    }

    private func load() async {
        guard let source = store.currentLive else { return }
        loading = channels.isEmpty
        errorText = ""
        do {
            channels = try await LiveService.fetch(urlString: source.url)
            if channels.isEmpty { errorText = "这个直播源没有解析到频道" }
        } catch {
            errorText = "直播源加载失败，检查源或网络"
        }
        loading = false
    }
}

struct ChannelRow: View {
    let channel: LiveChannel
    var body: some View {
        HStack(spacing: 12) {
            PosterImage(url: channel.logo)
                .frame(width: 52, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(channel.name).font(.subheadline.weight(.medium))
                    .foregroundColor(Theme.textPrimary).lineLimit(1)
                Text(channel.group).font(.caption)
                    .foregroundColor(Theme.textSecondary).lineLimit(1)
            }
            Spacer()
            if channel.allURLs.count > 1 {
                Text("\(channel.allURLs.count) 线路").font(.caption2)
                    .foregroundColor(Theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .glass(cornerRadius: 10)
            }
            Image(systemName: "play.circle.fill")
                .font(.system(size: 22)).foregroundColor(Theme.accent)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .cardBackground(cornerRadius: Theme.radiusPoster)
        .contentShape(Rectangle())
    }
}

// MARK: - 设置：源导入与管理（深色卡片，长按删除）

struct SettingsView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var importText = ""
    @State private var importResult = ""
    @State private var importing = false
    @State private var newName = ""
    @State private var newURL = ""
    @State private var newType: SourceType = .cms
    private var isPad: Bool { hSizeClass == .regular }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                PageHeader(title: "设置", subtitle: "源导入与管理")

                settingsCard(title: "粘贴配置导入") {
                    glassField("CMS 地址或 TVBox 配置链接", text: $importText)
                    HStack(spacing: 8) {
                        smallAccentButton(importing ? "导入中…" : "导入",
                                          disabled: importing || importText
                                              .trimmingCharacters(in: .whitespaces).isEmpty) {
                            Task { await importConfig() }
                        }
                        if importing { ProgressView().tint(Theme.accent) }
                    }
                    if !importResult.isEmpty {
                        Text(importResult).font(.caption).foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("TVBox 配置里 JS/JAR 蜘蛛站（type=3）iOS 不支持，会自动跳过，只导入 CMS/直播/弹幕源。")
                        .font(.caption2).foregroundColor(Theme.textTertiary)
                }

                settingsCard(title: "手动添加源") {
                    HStack(spacing: 8) {
                        Chip(title: "影视 CMS", selected: newType == .cms) { newType = .cms }
                        Chip(title: "直播 M3U", selected: newType == .live) { newType = .live }
                    }
                    glassField("名称", text: $newName)
                    glassField(newType == .cms ? "CMS 地址" : "M3U 地址", text: $newURL)
                    smallAccentButton("添加",
                                      disabled: newURL.trimmingCharacters(in: .whitespaces).isEmpty) {
                        store.add(name: newName.isEmpty
                                      ? (newType == .cms ? "影视源" : "直播源") : newName,
                                  url: newURL.trimmingCharacters(in: .whitespaces),
                                  type: newType)
                        newName = ""; newURL = ""
                    }
                }

                sourceList(title: "影视源", sources: store.allCMSSources,
                           currentID: store.currentCMS?.id) { store.selectCMS($0) }
                sourceList(title: "直播源", sources: store.allLiveSources,
                           currentID: store.currentLive?.id) { store.selectLive($0) }

                if !store.subscriptions.isEmpty {
                    settingsCard(title: "配置订阅") {
                        ForEach(store.subscriptions) { sub in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sub.name).font(.subheadline.weight(.medium))
                                        .foregroundColor(Theme.textPrimary).lineLimit(1)
                                    Text("\(sub.siteCount) 个源 · 跳过 \(sub.skipped)")
                                        .font(.caption2).foregroundColor(Theme.textSecondary)
                                    if let error = sub.lastError {
                                        Text(error).font(.caption2).foregroundColor(.orange)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button {
                                    Task { importResult = await store.refreshSubscription(sub) }
                                } label: {
                                    if store.refreshingSubscriptions.contains(sub.id) {
                                        ProgressView().tint(Theme.accent)
                                    } else {
                                        Label("更新", systemImage: "arrow.clockwise")
                                            .font(.caption.weight(.medium))
                                    }
                                }
                                .foregroundColor(Theme.textSecondary)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .glass(cornerRadius: 16)
                                .buttonStyle(.plain)
                                .disabled(sub.url.isEmpty)
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.deleteSubscription(sub, deleteSources: true)
                                } label: {
                                    Label("删除订阅及源", systemImage: "trash")
                                }
                            }
                            if sub.id != store.subscriptions.last?.id {
                                Divider().background(Theme.separator)
                            }
                        }
                    }
                }

                settingsCard(title: "关于") {
                    Text("CatTV Native 0.2.0 · 二期 UI").font(.caption)
                        .foregroundColor(Theme.textSecondary)
                    Text("收藏与历史保存在本机，长按卡片可删除。")
                        .font(.caption2).foregroundColor(Theme.textTertiary)
                }
            }
            .padding(.horizontal, pagePadding(isPad: isPad))
            .padding(.top, Theme.spacingSM)
            .padding(.bottom, Theme.spacingLG)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarHidden(true)
    }

    private func settingsCard<Content: View>(title: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingSM) {
            Text(title).font(.headline).foregroundColor(Theme.textPrimary)
            content()
        }
        .padding(Theme.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }

    private func glassField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .foregroundColor(Theme.textPrimary)
            .autocapitalization(.none).disableAutocorrection(true)
            .padding(.horizontal, 13).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.separator, lineWidth: 0.5)))
    }

    private func smallAccentButton(_ title: String, disabled: Bool,
                                   action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.semibold)).foregroundColor(.white)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .background(Capsule().fill(Theme.accent.opacity(disabled ? 0.35 : 0.9)))
            .buttonStyle(.plain)
            .disabled(disabled)
    }

    @ViewBuilder
    private func sourceList(title: String, sources: [MediaSource], currentID: UUID?,
                            select: @escaping (MediaSource) -> Void) -> some View {
        settingsCard(title: "\(title)（\(sources.count)）") {
            if sources.isEmpty {
                Text("暂无，导入配置或手动添加后出现在这里")
                    .font(.caption).foregroundColor(Theme.textSecondary)
            }
            ForEach(sources) { source in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(source.name).font(.subheadline.weight(.medium))
                                .foregroundColor(Theme.textPrimary).lineLimit(1)
                            if !source.enabled {
                                Text("已禁用").font(.caption2).foregroundColor(.orange)
                            }
                            if source.stale {
                                Text("已失效").font(.caption2).foregroundColor(.orange)
                            }
                        }
                        Text(source.url).font(.caption2)
                            .foregroundColor(Theme.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    if currentID == source.id {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(Theme.accent)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { select(source) }
                .contextMenu {
                    Button {
                        store.setEnabled(source, !source.enabled)
                    } label: {
                        Label(source.enabled ? "禁用" : "启用",
                              systemImage: source.enabled ? "pause.circle" : "play.circle")
                    }
                    Button(role: .destructive) { store.delete(source) } label: {
                        Label("删除源", systemImage: "trash")
                    }
                }
                if source.id != sources.last?.id {
                    Divider().background(Theme.separator)
                }
            }
            if !sources.isEmpty {
                Text("点选切换当前源，长按可禁用/删除")
                    .font(.caption2).foregroundColor(Theme.textTertiary)
            }
        }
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
