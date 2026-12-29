import SwiftUI
import AVKit
import UIKit
import ImageIO

// MARK: - 主题 / 外观

enum Theme {
    static var mode: String { UserDefaults.standard.string(forKey: "cattv.appearance.mode") ?? "dark" }
    static var isLight: Bool {
        if mode == "light" { return true }
        if mode == "system" { return UITraitCollection.current.userInterfaceStyle == .light }
        return false
    }
    static var bg: Color { isLight ? Color(red: 0.96, green: 0.97, blue: 0.98) : Color(red: 0.035, green: 0.047, blue: 0.063) }
    static var card: Color { isLight ? .white : Color(red: 0.09, green: 0.11, blue: 0.13) }
    static var cardLight: Color { isLight ? Color(red: 0.90, green: 0.92, blue: 0.94) : Color(red: 0.13, green: 0.16, blue: 0.19) }
    static var text: Color { isLight ? Color(red: 0.08, green: 0.10, blue: 0.13) : .white }
    static var accent: Color {
        switch UserDefaults.standard.string(forKey: "cattv.appearance.accent") ?? "green" {
        case "pink": return Color(red: 1.0, green: 0.42, blue: 0.62)
        case "blue": return Color(red: 0.25, green: 0.62, blue: 1.0)
        case "purple": return Color(red: 0.66, green: 0.45, blue: 1.0)
        case "orange": return Color(red: 1.0, green: 0.58, blue: 0.20)
        case "red": return Color(red: 1.0, green: 0.32, blue: 0.32)
        default: return Color(red: 0.16, green: 0.85, blue: 0.55) // 竹绿
        }
    }
    static let score = Color(red: 1.0, green: 0.72, blue: 0.25)
    static var secondary: Color { text.opacity(0.55) }
    static var posterRadius: CGFloat { 16 } // 大圆角海报卡，柔和不棱角突出
    static var gridMin: CGFloat {
        // v2.0 海报再大一点：换新 key，旧的 72 设置不再把海报压小
        let v = UserDefaults.standard.double(forKey: "cattv.appearance.gridMin2")
        return v > 0 ? min(max(CGFloat(v), 76), 112) : 88
    }
}

/// 全局液态玻璃背景：渐变 + 柔光色块，玻璃卡片在其上产生折射感（iOS 15 兼容）
struct GlassBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: Theme.isLight
                           ? [Color(red: 0.92, green: 0.96, blue: 1.0), Color(red: 0.98, green: 0.94, blue: 0.98), Color(red: 0.93, green: 0.99, blue: 0.96)]
                           : [Color(red: 0.02, green: 0.04, blue: 0.09), Color(red: 0.05, green: 0.03, blue: 0.10), Color(red: 0.02, green: 0.08, blue: 0.07)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Theme.accent.opacity(Theme.isLight ? 0.20 : 0.28))
                .frame(width: 420, height: 420).blur(radius: 90)
                .offset(x: -260, y: -320)
            Circle().fill(Color.purple.opacity(Theme.isLight ? 0.16 : 0.30))
                .frame(width: 460, height: 460).blur(radius: 100)
                .offset(x: 320, y: -180)
            Circle().fill(Color.blue.opacity(Theme.isLight ? 0.14 : 0.24))
                .frame(width: 520, height: 520).blur(radius: 110)
                .offset(x: 240, y: 380)
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// 液态玻璃卡片：毛玻璃 + 高光描边 + 柔影
    func liquidGlass(cornerRadius: CGFloat = 16) -> some View {
        self.background(.ultraThinMaterial)
            .background(Theme.isLight ? Color.white.opacity(0.35) : Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }
}

/// 外观设置变更时递增 revision，根视图据此重建以即时生效
final class AppearanceStore: ObservableObject {
    @Published var revision = 0
    func bump() { revision += 1 }
}

struct CowLogo: View {
    var size: CGFloat = 34
    var body: some View {
        if let icon = UIImage(named: "AppIconCow") ?? UIImage(named: "AppIcon") {
            Image(uiImage: icon).resizable().scaledToFill()
                .frame(width: size, height: size).clipped().cornerRadius(size * 0.22)
        } else {
            Text("🐄").font(.system(size: size * 0.85))
        }
    }
}

// MARK: - 根视图（iPad 侧边栏 / iPhone 底部 Tab）

enum AppTab: String, CaseIterable, Identifiable {
    case home = "首页"
    case search = "搜索"
    case channel = "频道"
    case live = "直播"
    case mine = "我的"
    case settings = "设置"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .channel: return "square.grid.2x2.fill"
        case .live: return "tv.fill"
        case .mine: return "person.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct ContentView: View {
    @Environment(\.horizontalSizeClass) var sizeClass
    @Environment(\.scenePhase) var scenePhase
    @EnvironmentObject var store: SourceStore
    @StateObject private var appearance = AppearanceStore()
    @State private var tab: AppTab = .home
    @State private var keyboardVisible = false
    @State private var playerPresented = false
    @State private var showSplash = UserDefaults.standard.string(forKey: "cattv.splash.style") != "off"

    var body: some View {
        ZStack(alignment: .bottom) {
            tabContent
            if !keyboardVisible && !playerPresented {
                capsuleNav
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: keyboardVisible)
        .animation(.easeInOut(duration: 0.22), value: playerPresented)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("cattv.playerPresented"))) { note in
            playerPresented = (note.object as? Bool) ?? false
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("cattv.openChannel"))) { note in
            // 主页点电影/电视剧等分类：跳到频道对应分类显示
            if let name = note.object as? String, !name.isEmpty {
                UserDefaults.standard.set(name, forKey: "cattv.pendingChannelTab")
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { tab = .channel }
        }
        .overlay {
            if showSplash {
                ZStack {
                    GlassBackground()
                    VStack(spacing: 16) {
                        if UserDefaults.standard.string(forKey: "cattv.splash.style") != "text",
                           let icon = UIImage(named: "AppIconCow") ?? UIImage(named: "AppIcon") {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 180, height: 180).cornerRadius(36)
                        } else {
                            Text("🐄").font(.system(size: 90))
                        }
                        Text(UserDefaults.standard.string(forKey: "cattv.splash.text") ?? "CatTV")
                            .font(.title2).bold().foregroundColor(Theme.text)
                    }
                }
                .transition(.opacity)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            withAnimation { showSplash = false }
        }
        .id(appearance.revision)
        .environmentObject(appearance)
        .background(GlassBackground())
        .preferredColorScheme(Theme.mode == "light" ? .light : (Theme.mode == "system" ? nil : .dark))
        .task { store.autoRefreshSubscriptions() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { store.autoRefreshSubscriptions() }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 6) {
            Button { tab = .home } label: { CowLogo(size: 40) }
                .buttonStyle(.plain).padding(.vertical, 12)
                .accessibilityLabel("返回首页")
            ForEach([AppTab.home, .search, .channel, .live, .mine]) { t in
                sidebarButton(t)
            }
            Spacer()
            sidebarButton(.settings)
        }
        .frame(width: 76)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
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
            .frame(width: 64, height: 60)
            .background(tab == t ? Theme.accent.opacity(0.14) : Color.clear)
            .cornerRadius(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // 伸缩标签胶囊导航：未选中只有灰图标，选中撑开黑色胶囊露出图标+文字
    private var capsuleNav: some View {
        HStack(spacing: 10) {
          HStack(spacing: 4) {
            ForEach(AppTab.allCases.filter { $0 != .search }) { t in
                let selected = tab == t
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { tab = t }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: t.icon).font(.system(size: 17, weight: .medium))
                        if selected {
                            Text(t.rawValue).font(.subheadline).bold().lineLimit(1).fixedSize()
                        }
                    }
                    .foregroundColor(selected ? (Theme.isLight ? .white : .black) : (Theme.isLight ? Color.black.opacity(0.78) : Color.white.opacity(0.88)))
                    .frame(width: selected ? 104 : 48, height: 50)
                    .background(selected ? (Theme.isLight ? Color.black : Color.white) : Color.clear)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
          }
          .padding(6)
          .background(.ultraThinMaterial)
          .background(Theme.isLight ? Color.white.opacity(0.85) : Color.black.opacity(0.72))
          .clipShape(Capsule())
          .overlay(Capsule().stroke(Theme.isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.28), lineWidth: 1))
          .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
          // 搜索单独一个胶囊导航
          Button {
              withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { tab = .search }
          } label: {
              HStack(spacing: 6) {
                  Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
                  if tab == .search { Text("搜索").font(.subheadline).bold() }
              }
              .foregroundColor(tab == .search ? (Theme.isLight ? .white : .black) : (Theme.isLight ? Color.black.opacity(0.78) : Color.white.opacity(0.88)))
              .frame(width: tab == .search ? 104 : 62, height: 50)
              .background(tab == .search ? (Theme.isLight ? Color.black : Color.white) : Color.clear)
              .clipShape(Capsule()).contentShape(Capsule())
          }
          .buttonStyle(.plain)
          .padding(6)
          .background(.ultraThinMaterial)
          .background(Theme.isLight ? Color.white.opacity(0.85) : Color.black.opacity(0.72))
          .clipShape(Capsule())
          .overlay(Capsule().stroke(Theme.isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.28), lineWidth: 1))
          .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: tab)
    }

    @ViewBuilder
    private var tabContent: some View {
        view(for: tab)
    }

    @ViewBuilder
    private func view(for t: AppTab) -> some View {
        switch t {
        case .home: HomeView()
        case .search: SearchView()
        case .channel: ChannelView()
        case .live: LiveView()
        case .mine: MineView()
        case .settings: SettingsView()
        }
    }
}


// MARK: - 拉取源选择面板（参考 CatTV 源切换界面思路，独立实现：分组/搜索/锁定/点选重拉）

struct SourcePickerView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var keyword = ""

    private var groups: [(name: String, sources: [MediaSource])] {
        var result: [(String, [MediaSource])] = []
        let filtered = store.cmsSources.filter {
            keyword.isEmpty || $0.name.localizedCaseInsensitiveContains(keyword)
        }
        for sub in store.subscriptions {
            let items = filtered.filter { $0.subscriptionID == sub.id }
            if !items.isEmpty { result.append((sub.name, items)) }
        }
        let manual = filtered.filter { $0.subscriptionID == nil }
        if !manual.isEmpty { result.append(("手动添加", manual)) }
        let others = filtered.filter { src in
            src.subscriptionID != nil && !store.subscriptions.contains { $0.id == src.subscriptionID }
        }
        if !others.isEmpty { result.append(("其他配置", others)) }
        return result
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary)
                    TextField("搜索源", text: $keyword)
                        .autocapitalization(.none).disableAutocorrection(true)
                        .foregroundColor(Theme.text)
                    if store.sourceLocked {
                        Label("已锁定", systemImage: "lock.fill")
                            .font(.caption).foregroundColor(Theme.accent)
                    }
                }
                .padding(12)
                .background(.ultraThinMaterial).cornerRadius(12)
                .padding(.horizontal, 16).padding(.top, 16)
                HStack(spacing: 12) {
                    Button {
                        store.selectAllCMS()
                    } label: {
                        Label("全部选取", systemImage: "checkmark.circle.fill")
                            .font(.subheadline).bold()
                            .foregroundColor(.black)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(Theme.accent).clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.sourceLocked)
                    .opacity(store.sourceLocked ? 0.45 : 1)
                    Text("已选 \(store.selectedCMSSources.count) / \(store.cmsSources.count) 个源")
                        .font(.caption).foregroundColor(Theme.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                List {
                    ForEach(groups, id: \.name) { group in
                        Section(header: Text("\(group.name) · \(group.sources.count) 个源")) {
                            ForEach(group.sources) { src in
                                Button {
                                    store.toggleCMSSelection(src)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: store.isSelectedCMS(src)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(store.isSelectedCMS(src)
                                                             ? Theme.accent : Theme.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(src.name).foregroundColor(Theme.text).lineLimit(1)
                                            Text(src.url).font(.caption2)
                                                .foregroundColor(Theme.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if src.stale {
                                            Text("已失效").font(.caption2).foregroundColor(.orange)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(store.sourceLocked)
                                .opacity(store.sourceLocked ? 0.45 : 1)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                Button {
                    store.sourceLocked.toggle()
                    if store.sourceLocked, let current = store.currentCMS {
                        store.selectedCMSID = current.id
                    }
                } label: {
                    Label(store.sourceLocked ? "解锁当前源" : "锁定当前源",
                          systemImage: store.sourceLocked ? "lock.open" : "lock.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
            .background(GlassBackground())
            .navigationTitle("选择源（可多选，已选 \(store.selectedCMSSources.count) 个）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct EmptySourceView: View {
    var text: String
    var body: some View {
        VStack(spacing: 12) {
            CowLogo(size: 72)
            Text(text).foregroundColor(Theme.secondary).multilineTextAlignment(.center)
            Text("到「设置」里添加你自己的源").font(.footnote).foregroundColor(Theme.secondary)
        }.padding()
    }
}

final class PosterCache {
    static let shared = NSCache<NSString, UIImage>()
    static func load(_ urlString: String) async -> UIImage? {
        let key = urlString as NSString
        if let cached = shared.object(forKey: key) { return cached }
        let normalized = urlString.hasPrefix("//") ? "https:" + urlString : urlString
        guard let url = URL(string: normalized) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.cachePolicy = .returnCacheDataElseLoad
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        // 豆瓣海报图床校验 Referer，不带会被 403，只剩占位图
        if let host = url.host, host.contains("doubanio") || host.contains("douban") {
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        } else if let host = url.host {
            req.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await FastNet.session.data(for: req),
              (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true,
              !data.isEmpty else { return nil }
        // 降采样到 480px，海报墙滚动不卡
        var image: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                image = UIImage(cgImage: cg)
            }
        }
        if image == nil { image = UIImage(data: data) }
        if let image = image { shared.setObject(image, forKey: key) }
        return image
    }
}

struct PosterImage: View {
    var urlString: String
    @State private var image: UIImage?
    var body: some View {
        // 固定容器裁剪：scaledToFill 的图片不能撑大/溢出海报格压住标题
        Color.clear
            .overlay(
                Group {
                    if let image = image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Theme.cardLight.overlay(CowLogo(size: 34))
                    }
                }
            )
            .clipped()
        .task(id: urlString) {
            if let cached = PosterCache.shared.object(forKey: urlString as NSString) {
                image = cached
            } else {
                image = await PosterCache.load(urlString)
            }
        }
    }
}

// MARK: - 多源合并工具

func taggedItems(_ items: [VodItem], source: MediaSource) -> [VodItem] {
    items.map { var c = $0; c.sourceName = source.name; c.sourceURL = source.url; return c }
}
/// 多源结果交错合并，按片名+年份去重
func mergeVodItems(_ lists: [[VodItem]]) -> [VodItem] {
    var seen = Set<String>(); var result: [VodItem] = []
    let maxCount = lists.map { $0.count }.max() ?? 0
    for i in 0..<maxCount {
        for list in lists where i < list.count {
            let item = list[i]
            let key = item.name + "|" + item.year
            if !item.name.isEmpty, seen.contains(key) { continue }
            seen.insert(key); result.append(item)
        }
    }
    return result
}
/// 在某个源的分类里找对应 tab 的分类 id（源有才拉取，没有跳过该源）
func categoryID(in categories: [CMSCategory], forTab tab: String) -> String? {
    let keys: [String: [String]] = [
        "电影": ["电影"], "电视剧": ["电视剧", "国产剧", "连续剧", "剧集"],
        "动漫": ["动漫", "动画"], "综艺": ["综艺"], "短剧": ["短剧"]]
    if let exact = categories.first(where: { $0.name == tab }) { return exact.id }
    for key in keys[tab] ?? [tab] {
        let matches = categories.filter { $0.name.contains(key) }
            .sorted { $0.name.count < $1.name.count }
        if let first = matches.first { return first.id }
    }
    return nil
}
func sourceForItem(_ item: VodItem, fallback: MediaSource?) -> MediaSource? {
    if !item.sourceURL.isEmpty {
        return MediaSource(name: item.sourceName, url: item.sourceURL, type: .cms)
    }
    return fallback
}

// MARK: - 首页

struct HomeView: View {
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @Environment(\.scenePhase) var scenePhase
    @State private var categories: [CMSCategory] = []
    @State private var selectedCategory: String?
    @State private var recommend: [VodItem] = []
    @State private var sections: [(title: String, items: [VodItem])] = []
    @State private var listItems: [VodItem] = []
    @State private var page = 1
    @State private var pageCount = 1
    @State private var keyword = ""
    @State private var searching = false
    @State private var loading = false
    @State private var errorText: String?
    @State private var bannerIndex = 0
    @State private var sourceCategories: [String: [CMSCategory]] = [:]
    @State private var homeGeneration = 0
    @State private var showSourcePicker = false

    private var source: MediaSource? { store.currentCMS }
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
            .background(GlassBackground())
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showSourcePicker) {
            SourcePickerView()
                .environmentObject(store)
        }
        .task {
            if let pending = UserDefaults.standard.string(forKey: "cattv.pendingSearch"), !pending.isEmpty {
                UserDefaults.standard.removeObject(forKey: "cattv.pendingSearch")
                keyword = pending
                startSearch()
            } else if recommend.isEmpty && !loading { await reloadHome() }
        }
        .onChange(of: store.selectedCMSIDs) { _ in
            // 多源选取变化：清旧内容，强制重新拉取（不被 loading 守卫吞掉）
            selectedCategory = nil; keyword = ""; searching = false
            categories = []; recommend = []; sections = []; listItems = []; errorText = nil
            loadHomeCache()
            Task { await reloadHome(force: true) }
        }
        .onChange(of: scenePhase) { phase in
            // 回前台自动重试加载，不清空已有内容
            if phase == .active && !loading && (recommend.isEmpty || errorText != nil) {
                Task { await reloadHome() }
            }
        }
    }

    // 顶部：固定分类（推荐/电影/电视剧/动漫/综艺/短剧）+ 多源选择；搜索在单独导航
    private let homeTabs = ["推荐", "电影", "电视剧", "动漫", "综艺", "短剧"]
    private var topBar: some View {
        HStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(homeTabs, id: \.self) { name in
                        topTab(name: name, id: name == "推荐" ? nil : name)
                    }
                }
                .padding(.horizontal, 4)
            }
            Spacer()
            Button { showSourcePicker = true } label: {
                HStack(spacing: 5) {
                    if loading { ProgressView().scaleEffect(0.8) }
                    Image(systemName: store.sourceLocked ? "lock.fill" : "server.rack")
                        .foregroundColor(store.sourceLocked ? Theme.accent : Theme.secondary)
                    Text(store.selectedCMSSources.count > 1
                         ? "\(store.selectedCMSSources.count) 个源"
                         : (source?.name ?? "选源"))
                        .font(.subheadline).foregroundColor(Theme.text).lineLimit(1)
                        .frame(maxWidth: 150, alignment: .leading)
                    Image(systemName: "chevron.down").font(.caption2).foregroundColor(Theme.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(.ultraThinMaterial).clipShape(Capsule())
                .overlay(Capsule().stroke(Theme.secondary.opacity(0.25), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func topTab(name: String, id: String?) -> some View {
        let selected = !searching && selectedCategory == id
        return Button {
            searching = false; keyword = ""
            if let id = id {
                // 点电影/电视剧/动漫/综艺/短剧：到频道对应分类显示
                NotificationCenter.default.post(name: Notification.Name("cattv.openChannel"), object: id)
            } else {
                selectedCategory = nil
            }
        } label: {
            VStack(spacing: 5) {
                Text(name)
                    .font(selected ? .headline : .body)
                    .foregroundColor(selected ? Theme.accent : Theme.text.opacity(0.85))
                    .lineLimit(1)
                RoundedRectangle(cornerRadius: 2)
                    .fill(selected ? Theme.accent : Color.clear)
                    .frame(width: 22, height: 3)
            }
            .padding(.vertical, 8).padding(.horizontal, 4)
            .contentShape(Rectangle())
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
                if let errorText = errorText, !recommend.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text(errorText).font(.caption).foregroundColor(Theme.text).lineLimit(2)
                        Spacer()
                        Button("重试") { Task { await reloadHome() } }
                            .font(.caption.bold()).foregroundColor(Theme.accent)
                    }
                    .padding(12).background(.ultraThinMaterial).cornerRadius(12)
                }
                // 固定高度占位：刷新提示出现/消失不挤动下面内容
                HStack(spacing: 8) {
                    if loading && !recommend.isEmpty {
                        ProgressView().scaleEffect(0.8)
                        Text("正在刷新…").font(.caption).foregroundColor(Theme.secondary)
                    }
                }
                .frame(height: 18, alignment: .leading)
                if !bannerItems.isEmpty {
                    if sizeClass == .regular {
                        HStack(alignment: .top, spacing: 16) {
                            banner.frame(maxWidth: .infinity)
                            if !rankItems.isEmpty { rankCard.frame(width: 320) }
                        }
                        .frame(height: 340)
                    } else {
                        banner
                        if !rankItems.isEmpty { rankCard }
                    }
                }
                if !history.records.isEmpty {
                    continueWatching
                }
                DoubanHotView { title in
                    keyword = title; startSearch()
                }
                ForEach(sections, id: \.title) { section in
                    posterRow(title: section.title, items: section.items,
                              moreCategory: CMSCategory(id: section.title, name: section.title))
                }
                if sections.isEmpty && !recommend.isEmpty {
                    posterRow(title: "主页推荐", items: recommend, moreCategory: nil)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 110) // 胶囊导航避让
        }
    }

    private var banner: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $bannerIndex) {
                ForEach(Array(bannerItems.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        ZStack(alignment: .bottomLeading) {
                            PosterImage(urlString: item.pic)
                                .frame(maxWidth: .infinity)
                                .frame(height: sizeClass == .regular ? 340 : 215)
                                .clipped()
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
        .frame(height: sizeClass == .regular ? 340 : 215)
        .clipped()
        .cornerRadius(16)
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            guard bannerItems.count > 1 else { return }
            withAnimation { bannerIndex = (bannerIndex + 1) % bannerItems.count }
        }
    }

    private var rankCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("热播榜").font(.headline).foregroundColor(Theme.text)
                Spacer()
                Button("更多 ›") {
                    NotificationCenter.default.post(name: Notification.Name("cattv.openChannel"), object: "电影")
                }.font(.subheadline).foregroundColor(Theme.secondary)
            }
            ForEach(Array(rankItems.enumerated()), id: \.element.id) { index, item in
                NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.headline)
                            .foregroundColor(index < 3 ? Theme.score : Theme.secondary)
                            .frame(width: 18)
                        PosterImage(urlString: item.pic)
                            .frame(width: 34, height: 44).clipped().cornerRadius(5)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).foregroundColor(Theme.text).lineLimit(1)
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
        .background(.ultraThinMaterial)
        .cornerRadius(16)
    }

    private var continueWatching: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title: "继续观看", moreCategory: nil)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(history.records.prefix(12)) { record in
                        ZStack(alignment: .topTrailing) {
                            NavigationLink(destination: ResolvedPlayView(
                                item: VodItem(id: record.vodID, name: record.name, pic: record.pic,
                                              remarks: record.remarks, year: "", area: "", actor: "",
                                              director: "", content: "", typeName: "", playFrom: "", playURL: ""),
                                fallbackSource: record.sourceURL.isEmpty ? nil : MediaSource(name: record.sourceName, url: record.sourceURL, type: .cms),
                                initialEpisodeURL: record.episodeURL,
                                initialEpisodeName: record.episodeName)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack {
                                        PosterImage(urlString: record.pic)
                                            .frame(width: 150, height: 84).clipped().cornerRadius(12)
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
                                            .frame(width: 150, height: 84)
                                            .cornerRadius(12)
                                        }
                                    }
                                    Text(record.name).foregroundColor(Theme.text).lineLimit(1)
                                    Text(continueSubtitle(record))
                                        .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                                }
                                .frame(width: 150, height: 150, alignment: .topLeading)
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
            Text(title).font(.title3).bold().foregroundColor(Theme.text)
                .lineLimit(1).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let category = moreCategory {
                Button("更多 ›") {
                    NotificationCenter.default.post(name: Notification.Name("cattv.openChannel"), object: category.id)
                }.font(.subheadline).foregroundColor(Theme.secondary)
            }
        }
    }

    private func posterRow(title: String, items: [VodItem], moreCategory: CMSCategory?) -> some View {
        // 海报墙（图1圈起样式）：多源合并、海报比 v1.9 大一点、不显示源名
        // 手工分行代替 LazyVGrid：行高确定，滚动不跳动
        let columns = sizeClass == .regular ? 10 : 4
        let shown = Array(items.prefix(columns * 3))
        let rows = stride(from: 0, to: shown.count, by: columns).map {
            Array(shown[$0..<min($0 + columns, shown.count)])
        }
        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title: title, moreCategory: moreCategory)
            VStack(spacing: 18) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, rowItems in
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(rowItems) { item in
                            NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                                VodCell(item: item)
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                        }
                        if rowItems.count < columns {
                            ForEach(0..<(columns - rowItems.count), id: \.self) { _ in
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
        }
    }

    // 分类 / 搜索列表
    private var listContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.gridMin), spacing: 14)], spacing: 18) {
                ForEach(listItems) { item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                    .onAppear {
                        if item.id == listItems.last?.id { Task { await loadMore() } }
                    }
                }
            }
            .padding(16)
            if listItems.isEmpty && !loading {
                Text("没有找到内容").foregroundColor(Theme.secondary).padding(.top, 40)
            }
            if page < pageCount {
                ProgressView("自动加载中…").foregroundColor(Theme.secondary)
                    .padding(.bottom, 24)
                    .onAppear { Task { await loadMore() } }
            }
        }
    }

    private func chip(_ word: String, history: Bool = false) -> some View {
        Button {
            keyword = word
            startSearch()
        } label: {
            Label(word, systemImage: history ? "clock" : "flame")
                .font(.caption).foregroundColor(Theme.text)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.ultraThinMaterial).cornerRadius(14)
        }
        .buttonStyle(.plain)
    }

    private func startSearch() {
        guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searching = true
        Task { await reloadList() }
    }

    private struct HomeCache: Codable {
        var recommend: [VodItem]
    }
    private var cacheKey: String {
        "cattv.homeCache.multi." + store.selectedCMSSources.map { $0.url }.joined(separator: "|")
    }
    private func loadHomeCache() {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let cache = try? JSONDecoder().decode(HomeCache.self, from: data),
              !cache.recommend.isEmpty else { return }
        recommend = cache.recommend
    }
    private func saveHomeCache() {
        let cache = HomeCache(recommend: recommend)
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    /// 多源并行拉取一页并合并；tab 为 nil 拉推荐，否则各源找对应分类（源没有该分类就跳过）
    private func fetchMerged(page: Int, tab: String?) async -> (items: [VodItem], pageCount: Int, anySuccess: Bool) {
        let sources = store.selectedCMSSources
        return await withTaskGroup(of: (Int, [VodItem], Int, Bool).self) { group in
            for (index, src) in sources.enumerated() {
                let knownCats = sourceCategories[src.url]
                group.addTask {
                    do {
                        var catID: String? = nil
                        if let tab = tab {
                            if let knownCats = knownCats {
                                catID = categoryID(in: knownCats, forTab: tab)
                                if catID == nil { return (index, [], 1, true) }
                            }
                        }
                        let result = try await CMSService.fetch(base: src.url, page: page,
                                                                categoryID: catID, keyword: nil)
                        if let tab = tab, knownCats == nil {
                            // 首次拉取先拿到分类，再按分类拉一次
                            guard let cid = categoryID(in: result.categories, forTab: tab) else {
                                return (index, [], 1, true)
                            }
                            let retry = try await CMSService.fetch(base: src.url, page: page,
                                                                   categoryID: cid, keyword: nil)
                            return (index, taggedItems(retry.items, source: src), retry.pageCount, true)
                        }
                        return (index, taggedItems(result.items, source: src), result.pageCount, true)
                    } catch {
                        return (index, [], 1, false)
                    }
                }
            }
            var lists: [(Int, [VodItem])] = []
            var maxPage = 1; var anySuccess = false
            for await (index, items, pc, ok) in group {
                lists.append((index, items)); maxPage = max(maxPage, pc)
                if ok { anySuccess = true }
            }
            let ordered = lists.sorted { $0.0 < $1.0 }.map { $0.1 }
            return (mergeVodItems(ordered), maxPage, anySuccess)
        }
    }

    private func reloadHome(force: Bool = false) async {
        guard !store.selectedCMSSources.isEmpty, force || !loading else { return }
        homeGeneration += 1
        let generation = homeGeneration
        if recommend.isEmpty { loadHomeCache() }
        loading = true; bannerIndex = 0
        // 先并行拉各源分类+推荐
        let sources = store.selectedCMSSources
        await withTaskGroup(of: (String, [CMSCategory]).self) { group in
            for src in sources {
                group.addTask {
                    let result = try? await CMSService.fetch(base: src.url, page: 1,
                                                             categoryID: nil, keyword: nil)
                    return (src.url, result?.categories ?? [])
                }
            }
            for await (url, cats) in group where !cats.isEmpty {
                sourceCategories[url] = cats
            }
        }
        guard generation == homeGeneration else { return }
        let merged = await fetchMerged(page: 1, tab: nil)
        guard generation == homeGeneration else { return }
        if merged.anySuccess && !merged.items.isEmpty {
            recommend = merged.items
            errorText = nil
            saveHomeCache()
        } else if recommend.isEmpty {
            errorText = "选取的源加载失败，检查源或换源重试"
        }
        // 固定分类行：电影/电视剧/动漫/综艺/短剧，多源合并
        // 先攒齐再一次赋值，逐个 append 会让主页滚动跳动
        var newSections: [(title: String, items: [VodItem])] = []
        for tab in ["电影", "电视剧", "动漫", "综艺", "短剧"] {
            let result = await fetchMerged(page: 1, tab: tab)
            guard generation == homeGeneration else { return }
            if !result.items.isEmpty {
                newSections.append((title: tab, items: result.items))
            }
        }
        if !newSections.isEmpty { sections = newSections }
        if generation == homeGeneration { loading = false }
    }

    private func reloadList() async {
        loading = true; page = 1
        if searching {
            listItems = await AggregateSearch.search(keyword: keyword, sources: store.selectedCMSSources)
            pageCount = 1
            loading = false
            return
        }
        let result = await fetchMerged(page: 1, tab: selectedCategory)
        listItems = result.items
        pageCount = result.pageCount
        if listItems.isEmpty && !result.anySuccess {
            errorText = "加载失败，检查源或换源重试"
        }
        loading = false
    }

    private func loadMore() async {
        guard page < pageCount, !loading, !searching else { return }
        loading = true
        let result = await fetchMerged(page: page + 1, tab: selectedCategory)
        page += 1
        pageCount = result.pageCount
        let existing = Set(listItems.map { $0.name + "|" + $0.year })
        listItems.append(contentsOf: result.items.filter { !existing.contains($0.name + "|" + $0.year) })
        loading = false
    }
}

struct VodCell: View {
    var item: VodItem
    var body: some View {
        // 参考样式：浅色卡片底 + 内留白 + 大圆角海报 + 标题居中 + 评分角标
        VStack(alignment: .center, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: item.pic)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .cornerRadius(Theme.posterRadius)
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption2).foregroundColor(.white).lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.65)).cornerRadius(6)
                        .padding(5)
                }
                if !item.score.isEmpty && item.score != "0" && item.score != "0.0" {
                    VStack {
                        HStack {
                            Spacer()
                            Text(item.score).font(.caption2).bold().foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Theme.score).cornerRadius(8)
                        }
                        Spacer()
                    }.padding(5)
                }
            }
            Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.tail)
                .foregroundColor(Theme.isLight ? Color(red: 0.12, green: 0.14, blue: 0.18) : Theme.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .center)
            // 不显示源的名字；固定行高，卡片高度一致不跳动
            Text([item.year, item.typeName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .center)
        }
        .padding(8)
        .background(Theme.isLight ? Color.white : Color.white.opacity(0.10))
        .background(.ultraThinMaterial)
        .cornerRadius(20)
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(Color.white.opacity(Theme.isLight ? 0.5 : 0.16), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
        .contentShape(Rectangle())
    }
}
// MARK: - 搜索（单独导航页，无最近搜索）

struct SearchView: View {
    @EnvironmentObject var store: SourceStore
    @State private var keyword = ""
    @State private var results: [VodItem] = []
    @State private var loading = false
    @State private var searched = false
    @StateObject private var voice = VoiceSearcher()
    @FocusState private var focused: Bool

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary)
                    TextField("聚合搜索：片名、演员或拼音", text: $keyword)
                        .autocapitalization(.none).disableAutocorrection(true)
                        .foregroundColor(Theme.text)
                        .focused($focused)
                        .onSubmit { startSearch() }
                    Button {
                        voice.toggle { text in
                            if !text.isEmpty { keyword = text; startSearch() }
                        }
                    } label: {
                        Image(systemName: voice.listening ? "mic.fill" : "mic")
                            .foregroundColor(voice.listening ? .red : Theme.secondary)
                    }.buttonStyle(.plain)
                    if !keyword.isEmpty {
                        Button { keyword = ""; results = []; searched = false } label: {
                            Image(systemName: "xmark.circle.fill").foregroundColor(Theme.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(.ultraThinMaterial).clipShape(Capsule())
                .padding(16)
                if loading {
                    Spacer(); ProgressView("搜索中…").foregroundColor(Theme.secondary); Spacer()
                } else if results.isEmpty {
                    Spacer()
                    Text(searched ? "没有找到内容" : "在选取的 \(store.selectedCMSSources.count) 个源里聚合搜索")
                        .foregroundColor(Theme.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.gridMin), spacing: 14)], spacing: 18) {
                            ForEach(results) { item in
                                NavigationLink(destination: DetailView(
                                    item: item,
                                    source: sourceForItem(item, fallback: store.currentCMS))) {
                                    VodCell(item: item)
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(16).padding(.bottom, 110)
                    }
                }
            }
            .background(GlassBackground())
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .onAppear { focused = true }
    }

    private func startSearch() {
        let word = keyword.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty else { return }
        loading = true; searched = true
        Task {
            results = await AggregateSearch.search(keyword: word, sources: store.selectedCMSSources)
            loading = false
        }
    }
}

// MARK: - 频道（分类总览）

struct ChannelView: View {
    @EnvironmentObject var store: SourceStore
    @State private var sourceCategories: [String: [CMSCategory]] = [:]
    @State private var items: [VodItem] = []
    @State private var tab = "电影"
    @State private var channelGeneration = 0
    @State private var loadedTab = ""
    @State private var showSourcePicker = false
    @State private var typeFilter = "全部"
    @State private var areaFilter = "全部"
    @State private var yearFilter = "全部"
    @State private var sort = "最热"
    @State private var page = 1
    @State private var pageCount = 1
    @State private var loading = false
    @State private var showFilters = true

    private var source: MediaSource? { store.currentCMS }
    // 频道只显示这 5 个分类，不再把各源细分分类全堆出来
    private var tabs: [String] { ["电影", "电视剧", "动漫", "综艺", "短剧"] }
    private var shown: [VodItem] {
        var list = items.filter {
            (typeFilter == "全部" || $0.typeName.contains(typeFilter)) &&
            (areaFilter == "全部" || $0.area.contains(areaFilter)) &&
            (yearFilter == "全部" || $0.year == yearFilter)
        }
        switch sort {
        case "最新": list.sort { $0.year > $1.year }
        case "高分": list.sort { (Double($0.score) ?? 0) > (Double($1.score) ?? 0) }
        default: break
        }
        return list
    }

    var body: some View {
        NavigationView {
            Group {
                if store.cmsSources.isEmpty {
                    EmptySourceView(text: "还没有点播源")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        topTabs
                        if showFilters { filterCard }
                        sortRow
                        grid
                    }
                }
            }
            .background(GlassBackground())
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showSourcePicker) {
            SourcePickerView().environmentObject(store)
        }
        .task {
            var needReload = items.isEmpty
            if let pending = UserDefaults.standard.string(forKey: "cattv.pendingChannelTab"),
               tabs.contains(pending) {
                UserDefaults.standard.removeObject(forKey: "cattv.pendingChannelTab")
                if pending != loadedTab { needReload = true }
                tab = pending
            }
            if needReload { await reload() }
        }
        .onChange(of: store.selectedCMSIDs) { _ in sourceCategories = [:]; Task { await reload() } }
    }

    private var topTabs: some View {
        HStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 24) {
                    ForEach(tabs, id: \.self) { name in
                        Button {
                            tab = name
                            Task { await reload() }
                        } label: {
                            VStack(spacing: 5) {
                                Text(name).font(tab == name ? .headline : .body)
                                    .foregroundColor(tab == name ? Theme.accent : Theme.text.opacity(0.85))
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(tab == name ? Theme.accent : Color.clear)
                                    .frame(width: 22, height: 3)
                            }
                            .padding(.vertical, 8).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 4)
            }
            Button { showSourcePicker = true } label: {
                Label(store.selectedCMSSources.count > 1 ? "\(store.selectedCMSSources.count) 个源" : (source?.name ?? "选源"),
                      systemImage: "server.rack")
                    .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var filterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            filterRow(title: "类型", options: ["全部", "剧情", "爱情", "喜剧", "悬疑", "古装", "都市", "家庭", "犯罪", "刑侦", "奇幻", "科幻", "武侠", "仙侠"], value: $typeFilter)
            filterRow(title: "地区", options: ["全部", "华语", "欧美", "中国大陆", "中国香港", "中国台湾", "日本", "韩国", "美国", "英国", "法国", "德国", "意大利", "西班牙"], value: $areaFilter)
            filterRow(title: "年份", options: ["全部"] + (0..<13).map { String(2026 - $0) }, value: $yearFilter)
        }
        .padding(14)
        .background(.ultraThinMaterial)
        .cornerRadius(14)
        .padding(.horizontal, 16).padding(.top, 10)
    }

    private func filterRow(title: String, options: [String], value: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.caption).foregroundColor(Theme.secondary).frame(width: 36, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(options, id: \.self) { option in
                        Button(option) { value.wrappedValue = option }
                            .font(.subheadline)
                            .foregroundColor(value.wrappedValue == option ? .black : Theme.text.opacity(0.85))
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(value.wrappedValue == option ? Theme.accent : Color.clear)
                            .cornerRadius(14)
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var sortRow: some View {
        HStack(spacing: 22) {
            ForEach(["最热", "最新", "高分"], id: \.self) { name in
                Button(name) { sort = name }
                    .font(sort == name ? .headline : .body)
                    .foregroundColor(sort == name ? Theme.text : Theme.secondary)
                    .buttonStyle(.plain)
            }
            Spacer()
            Button(showFilters ? "收起筛选" : "展开筛选") { showFilters.toggle() }
                .font(.caption).foregroundColor(Theme.secondary).buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var grid: some View {
        ScrollView {
            if loading && items.isEmpty {
                ProgressView("加载中…").padding(.top, 60)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.gridMin), spacing: 14)], spacing: 18) {
                ForEach(shown) { item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                    .onAppear {
                        if item.id == shown.last?.id { Task { await loadMore() } }
                    }
                }
            }.padding(.horizontal, 16)
            if shown.isEmpty && !loading {
                Text("没有符合筛选的内容").foregroundColor(Theme.secondary).padding(.top, 40)
            }
            if page < pageCount {
                ProgressView("自动加载中…").foregroundColor(Theme.secondary)
                    .padding(.vertical, 20)
                    .onAppear { Task { await loadMore() } }
            }
        }
    }

    /// 频道分类从选取的源拉取：各源分类取并集，源有才显示；内容多源并行合并
    private func fetchChannel(page: Int) async -> (items: [VodItem], pageCount: Int) {
        let sources = store.selectedCMSSources
        let currentTab = tab
        let known = sourceCategories
        return await withTaskGroup(of: (Int, [VodItem], Int).self) { group in
            for (index, src) in sources.enumerated() {
                group.addTask {
                    do {
                        // 5 大分类映射到各源对应分类（源没有就跳过该源）
                        var catID: String? = nil
                        if let cats = known[src.url] {
                            catID = categoryID(in: cats, forTab: currentTab)
                        } else {
                            let first = try await CMSService.fetch(base: src.url, page: 1,
                                                                   categoryID: nil, keyword: nil)
                            catID = categoryID(in: first.categories, forTab: currentTab)
                        }
                        guard let cid = catID else { return (index, [], 1) }
                        let r = try await CMSService.fetch(base: src.url, page: page,
                                                           categoryID: cid, keyword: nil)
                        return (index, taggedItems(r.items, source: src), r.pageCount)
                    } catch {
                        return (index, [], 1)
                    }
                }
            }
            var lists: [(Int, [VodItem])] = []; var maxPage = 1
            for await (index, items, pc) in group {
                lists.append((index, items)); maxPage = max(maxPage, pc)
            }
            return (mergeVodItems(lists.sorted { $0.0 < $1.0 }.map { $0.1 }), maxPage)
        }
    }

    private func reload() async {
        guard !store.selectedCMSSources.isEmpty else { return }
        channelGeneration += 1
        let generation = channelGeneration
        loadedTab = tab
        loading = true; page = 1
        // 拉各源分类只用于把 5 大分类映射到源内分类，不展示细分
        if sourceCategories.isEmpty {
            let sources = store.selectedCMSSources
            await withTaskGroup(of: (String, [CMSCategory]).self) { group in
                for src in sources {
                    group.addTask {
                        let r = try? await CMSService.fetch(base: src.url, page: 1,
                                                            categoryID: nil, keyword: nil)
                        return (src.url, r?.categories ?? [])
                    }
                }
                for await (url, cats) in group where !cats.isEmpty {
                    sourceCategories[url] = cats
                }
            }
        }
        guard generation == channelGeneration else { return }
        let result = await fetchChannel(page: 1)
        guard generation == channelGeneration else { return }
        items = result.items; pageCount = result.pageCount
        loading = false
    }

    private func loadMore() async {
        guard page < pageCount, !loading else { return }
        loading = true
        let result = await fetchChannel(page: page + 1)
        page += 1; pageCount = result.pageCount
        let existing = Set(items.map { $0.name + "|" + $0.year })
        items.append(contentsOf: result.items.filter { !existing.contains($0.name + "|" + $0.year) })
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.gridMin), spacing: 14)], spacing: 18) {
                ForEach(items) { item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                    .onAppear {
                        if item.id == items.last?.id, page < pageCount {
                            Task { await load(next: page + 1) }
                        }
                    }
                }
            }
            .padding(16)
            if page < pageCount {
                ProgressView("自动加载中…").foregroundColor(Theme.secondary)
                    .padding(.bottom, 24)
                    .onAppear { Task { await load(next: page + 1) } }
            }
        }
        .background(GlassBackground())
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

// MARK: - 我的（收藏 + 观看历史）

struct MineView: View {
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @State private var segment = 0

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    Text("收藏").tag(0)
                    Text("观看历史").tag(1)
                    Text("本地下载").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(14)
                if segment == 0 {
                    favoritesList
                } else if segment == 1 {
                    historyList
                } else {
                    ScrollView { LocalLibraryView().padding(16) }
                }
            }
            .background(GlassBackground())
            .navigationTitle("我的")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if segment == 1 && !history.records.isEmpty {
                        Button("清空") { history.clear() }.foregroundColor(Theme.secondary)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var favoritesList: some View {
        if favorites.items.isEmpty {
            VStack(spacing: 12) {
                CowLogo(size: 72)
                Text("还没有收藏").foregroundColor(Theme.secondary)
                Text("在播放页点「收藏」，影片会出现在这里")
                    .font(.footnote).foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.gridMin), spacing: 14)], spacing: 18) {
                    ForEach(favorites.items) { fav in
                        NavigationLink(destination: ResolvedPlayView(
                            item: VodItem(id: fav.vodID, name: fav.name, pic: fav.pic,
                                          remarks: fav.remarks, year: fav.year, area: "", actor: "",
                                          director: "", content: "", typeName: fav.typeName,
                                          playFrom: "", playURL: ""),
                            fallbackSource: fav.sourceURL.isEmpty ? nil : MediaSource(name: fav.sourceName, url: fav.sourceURL, type: .cms))) {
                            VodCell(item: VodItem(id: fav.vodID, name: fav.name, pic: fav.pic,
                                                  remarks: fav.remarks, year: fav.year, area: "",
                                                  actor: "", director: "", content: "",
                                                  typeName: fav.typeName, playFrom: "", playURL: ""))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) { favorites.remove(fav) } label: {
                                Label("取消收藏", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    @ViewBuilder
    private var historyList: some View {
        if history.records.isEmpty {
            VStack(spacing: 12) {
                CowLogo(size: 72)
                Text("还没有观看记录").foregroundColor(Theme.secondary)
                Text("播放过的影片会出现在这里，首页也能继续观看")
                    .font(.footnote).foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(history.records) { record in
                    NavigationLink(destination: ResolvedPlayView(
                        item: VodItem(id: record.vodID, name: record.name, pic: record.pic,
                                      remarks: record.remarks, year: "", area: "", actor: "",
                                      director: "", content: "", typeName: "", playFrom: "", playURL: ""),
                        fallbackSource: record.sourceURL.isEmpty ? nil : MediaSource(name: record.sourceName, url: record.sourceURL, type: .cms),
                        initialEpisodeURL: record.episodeURL,
                        initialEpisodeName: record.episodeName)) {
                        HStack(spacing: 12) {
                            PosterImage(urlString: record.pic)
                                .frame(width: 52, height: 72).clipped().cornerRadius(6)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.name).foregroundColor(Theme.text).lineLimit(1)
                                Text(record.episodeName)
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
}

// MARK: - 详情（新播放页）

struct DetailView: View {
    var item: VodItem
    var source: MediaSource?
    var body: some View {
        PlayPageView(item: normalizedItem, source: resolvedSource)
    }
    private var resolvedSource: MediaSource? {
        if !item.sourceURL.isEmpty {
            return MediaSource(name: item.sourceName, url: item.sourceURL, type: .cms)
        }
        return source
    }
    private var normalizedItem: VodItem {
        var copy = item
        // 聚合搜索 id 形如 sourceURL|vodID，还原真实 vodID
        if copy.id.contains("|"), let last = copy.id.split(separator: "|").last {
            copy.id = String(last)
        }
        return copy
    }
}

// MARK: - 最近播放/收藏换源解析（按片名在当前源重搜，找不到去其他启用源）

struct ResolvedPlayView: View {
    var item: VodItem
    var fallbackSource: MediaSource?
    var initialEpisodeURL: String? = nil
    var initialEpisodeName: String = ""
    @EnvironmentObject var store: SourceStore
    @State private var resolved: (item: VodItem, source: MediaSource?)?
    @State private var status = "正在当前源查找…"

    var body: some View {
        Group {
            if let resolved = resolved {
                PlayPageView(item: resolved.item, source: resolved.source,
                             initialEpisodeURL: initialEpisodeURL,
                             initialEpisodeName: initialEpisodeName)
            } else {
                VStack(spacing: 14) {
                    CowLogo(size: 64)
                    ProgressView()
                    Text(status).foregroundColor(Theme.secondary)
                    Text(item.name).font(.headline).foregroundColor(Theme.text)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(GlassBackground())
            }
        }
        .task { await resolve() }
    }

    private func resolve() async {
        // 1) 当前源按片名搜索，精确同名优先
        if let current = store.currentCMS,
           let hit = await search(name: item.name, in: current) {
            resolved = hit; return
        }
        // 2) 其他已启用源并行找
        status = "当前源没找到，正在其他源查找…"
        let others = store.cmsSources.filter { $0.id != store.currentCMS?.id }
        let results = await AggregateSearch.search(keyword: item.name, sources: others)
        if let hit = bestMatch(results) {
            var copy = hit
            let src = MediaSource(name: hit.sourceName, url: hit.sourceURL, type: .cms)
            if copy.id.contains("|"), let last = copy.id.split(separator: "|").last {
                copy.id = String(last)
            }
            resolved = (copy, src); return
        }
        // 3) 都找不到才回退旧源记录
        status = "其他源也没找到，使用原记录"
        resolved = (item, fallbackSource)
    }

    private func search(name: String, in source: MediaSource) async -> (VodItem, MediaSource?)? {
        guard let page = try? await CMSService.fetch(base: source.url, page: 1,
                                                      categoryID: nil, keyword: name),
              let hit = bestMatch(page.items) else { return nil }
        return (hit, source)
    }

    private func bestMatch(_ items: [VodItem]) -> VodItem? {
        items.first { $0.name == item.name }
            ?? items.first { $0.name.contains(item.name) || item.name.contains($0.name) }
    }
}

// MARK: - 直播（M3U）

struct LiveView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @State private var channels: [LiveChannel] = []
    @State private var keyword = ""
    @State private var loading = false
    @State private var errorText: String?
    @State private var selectedGroup: String? = nil
    @State private var selectedChannel: LiveChannel?
    @State private var liveLineIndex = 0
    @StateObject private var controller = PlayerController()

    private var source: MediaSource? { store.currentLive }
    private var groups: [String] {
        var seen: [String] = []
        for c in channels where !c.group.isEmpty && !seen.contains(c.group) { seen.append(c.group) }
        return seen
    }
    private var filtered: [LiveChannel] {
        channels.filter { c in
            (selectedGroup == nil || c.group == selectedGroup) &&
            (keyword.isEmpty || c.name.localizedCaseInsensitiveContains(keyword))
        }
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
                } else if sizeClass == .regular {
                    // iPad：左频道栏 + 右播放区（参考 Panda 布局独立实现）
                    HStack(alignment: .top, spacing: 14) {
                        channelPanel.frame(width: 360)
                        VStack(alignment: .leading, spacing: 12) {
                            playerArea
                            if let ch = selectedChannel {
                                Text(ch.name).font(.title3).bold().foregroundColor(Theme.text)
                                HStack(spacing: 10) {
                                    Text([ch.group, source?.name ?? ""].filter { !$0.isEmpty }
                                        .joined(separator: " · "))
                                        .font(.caption).foregroundColor(Theme.secondary)
                                    if ch.allURLs.count > 1 {
                                        Text("线路 \(liveLineIndex + 1)/\(ch.allURLs.count)")
                                            .font(.caption).foregroundColor(Theme.accent)
                                        Button("换线路") { nextLiveLine() }
                                            .font(.caption).foregroundColor(Theme.accent)
                                    }
                                }
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(14)
                    .padding(.bottom, 84)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            playerArea
                            if let ch = selectedChannel {
                                Text(ch.name).font(.headline).foregroundColor(Theme.text)
                            }
                            groupChips
                            channelGrid
                        }
                        .padding(14)
                        .padding(.bottom, 96)
                    }
                }
            }
            .background(GlassBackground())
            .navigationTitle("直播")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if store.liveSources.count > 1 {
                        Menu {
                            ForEach(store.liveSources) { s in
                                Button(s.name) {
                                    store.selectLive(s)
                                    selectedChannel = nil; channels = []
                                    controller.stop()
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
        .onDisappear { controller.stop() }
    }

    private var playerArea: some View {
        Group {
            if selectedChannel == nil {
                ZStack {
                    Color.black
                    VStack(spacing: 10) {
                        Image(systemName: "tv").font(.largeTitle).foregroundColor(.white.opacity(0.7))
                        Text("点频道开始播放").foregroundColor(.white.opacity(0.8))
                    }
                }
            } else {
                PlayerSurface(controller: controller, title: selectedChannel?.name ?? "直播")
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .cornerRadius(14)
        .clipped()
    }

    private var channelPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary).font(.caption)
                TextField("搜索频道", text: $keyword)
                    .foregroundColor(Theme.text).autocapitalization(.none).disableAutocorrection(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.ultraThinMaterial).cornerRadius(10)
            groupChips
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(filtered) { channel in channelRow(channel) }
                }
            }
        }
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                groupChip(name: "全部", value: nil)
                ForEach(groups, id: \.self) { group in
                    groupChip(name: group, value: group)
                }
            }
        }
    }

    private func groupChip(name: String, value: String?) -> some View {
        let selected = selectedGroup == value
        return Button { selectedGroup = value } label: {
            Text(name).font(.subheadline).lineLimit(1)
                .foregroundColor(selected ? .black : Theme.text)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(selected ? Theme.accent : Theme.card)
                .cornerRadius(16)
        }
        .buttonStyle(.plain)
    }

    private func channelRow(_ channel: LiveChannel) -> some View {
        let selected = selectedChannel?.id == channel.id
        return Button { play(channel) } label: {
            HStack(spacing: 10) {
                AsyncImage(url: URL(string: channel.logo)) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Image(systemName: "tv").foregroundColor(Theme.secondary)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(channel.name).foregroundColor(Theme.text).lineLimit(1)
                    if !channel.group.isEmpty {
                        Text(channel.allURLs.count > 1 ? "\(channel.group) · \(channel.allURLs.count)条线路" : channel.group)
                            .font(.caption2).foregroundColor(Theme.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "play.circle.fill").foregroundColor(Theme.accent)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(selected ? Theme.accent.opacity(0.16) : Theme.card)
            .cornerRadius(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var channelGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            ForEach(filtered) { channel in channelRow(channel) }
        }
    }

    private func play(_ channel: LiveChannel) {
        selectedChannel = channel
        liveLineIndex = 0
        loadLiveLine()
    }

    private func loadLiveLine() {
        guard let ch = selectedChannel, ch.allURLs.indices.contains(liveLineIndex) else { return }
        controller.onFailure = { [self] _ in
            // 当前线路播不出来，自动换下一条
            if liveLineIndex + 1 < ch.allURLs.count {
                liveLineIndex += 1
                loadLiveLine()
            }
        }
        controller.load(urlString: ch.allURLs[liveLineIndex])
    }

    private func nextLiveLine() {
        guard let ch = selectedChannel, !ch.allURLs.isEmpty else { return }
        liveLineIndex = (liveLineIndex + 1) % ch.allURLs.count
        loadLiveLine()
    }

    private func reload() async {
        guard let source = source else { return }
        loading = true; errorText = nil
        do {
            channels = try await LiveService.fetch(urlString: source.url)
            if channels.isEmpty {
                errorText = "没有解析到频道，请检查直播源地址"
            }
            // 进入直播页不自动播放，点频道才播
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
        }
        loading = false
    }
}

// MARK: - 播放器（简单页包装）

struct PlayerView: View {
    var title: String
    var urlString: String
    var record: WatchRecord? = nil
    var body: some View {
        SimplePlayerView(title: title, urlString: urlString, record: record)
    }
}

// MARK: - 设置（分类导航 + 分区卡片，参考截图4独立实现）

enum SettingsSection: String, CaseIterable, Identifiable {
    case vod = "点播源"
    case live = "直播源"
    case danmaku = "弹幕源"
    case cloud = "网盘源"
    case playback = "播放"
    case appearance = "外观"
    case about = "关于"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .vod: return "film.fill"
        case .live: return "tv.fill"
        case .danmaku: return "text.bubble.fill"
        case .cloud: return "icloud.fill"
        case .playback: return "play.circle.fill"
        case .appearance: return "paintbrush.fill"
        case .about: return "info.circle.fill"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @AppStorage("cattv.settings.section") private var sectionRaw = SettingsSection.vod.rawValue
    private var section: SettingsSection {
        get { SettingsSection(rawValue: sectionRaw) ?? .vod }
        set { sectionRaw = newValue.rawValue }
    }
    @State private var keyword = ""
    @State private var settingsKeyword = ""
    @State private var showingAdd = false
    @State private var addType: SourceType = .tvbox
    @State private var editing: MediaSource?
    @State private var testResults: [UUID: Bool] = [:]
    @State private var testing: Set<UUID> = []
    @State private var expandedGroups: Set<String> = ["manual"]
    @State private var refreshMessage: String?
    @EnvironmentObject var appearance: AppearanceStore
    @AppStorage("cattv.appearance.accent") private var accentName = "green"
    @AppStorage("cattv.appearance.mode") private var appearanceMode = "dark"
    @AppStorage("cattv.appearance.gridMin2") private var gridMin = 88.0
    @AppStorage("cattv.danmaku.defaultOn") private var danmakuDefaultOn = true
    @AppStorage("cattv.playback.autoNext") private var autoNext = true
    @AppStorage("cattv.splash.text") private var splashText = "CatTV"
    @AppStorage("cattv.splash.style") private var splashStyle = "cow"
    @State private var cloudKind = "webdav"
    @State private var cloudName = ""
    @State private var cloudURL = ""

    var body: some View {
        NavigationView {
            Group {
                VStack(spacing: 0) {
                    settingsSearchBar
                    if sizeClass == .regular {
                        HStack(alignment: .top, spacing: 0) {
                            sideNav.frame(width: 210)
                            Divider().background(Color.white.opacity(0.08))
                            sectionContent
                        }
                    } else {
                        topNav
                        sectionContent
                    }
                }
            }
            .background(GlassBackground())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline) // 避免大标题压住搜索框
            .sheet(isPresented: $showingAdd) {
                AddSourceView(initialType: addType)
            }
            .sheet(item: $editing) { source in
                EditSourceView(source: source)
            }
        }
        .navigationViewStyle(.stack)
    }

    // 顶部整行搜索设置项（参考 meow 设置布局思路，独立实现）
    private var settingsSearchBar: some View {
        HStack(spacing: 10) {
            Label("指南", systemImage: "questionmark.circle")
                .font(.caption).foregroundColor(Theme.text)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.thinMaterial).cornerRadius(16)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary)
                TextField("搜索设置项（如 源 / 主题 / 弹幕）", text: $settingsKeyword)
                    .foregroundColor(Theme.text)
                    .autocapitalization(.none).disableAutocorrection(true)
                if !settingsKeyword.isEmpty {
                    Button { settingsKeyword = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(Theme.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(.ultraThinMaterial).cornerRadius(12)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var visibleSections: [SettingsSection] {
        settingsKeyword.isEmpty ? SettingsSection.allCases
            : SettingsSection.allCases.filter { $0.rawValue.contains(settingsKeyword) }
    }

    private var sideNav: some View {
        ScrollView(showsIndicators: false) {
        VStack(alignment: .leading, spacing: 4) {
            Text("设置").font(.largeTitle).bold().foregroundColor(Theme.text)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
            Text("本页导航").font(.caption).foregroundColor(Theme.secondary)
                .padding(.horizontal, 14).padding(.vertical, 6)
            ForEach(Array(visibleSections.enumerated()), id: \.element.id) { index, item in
                Button {
                    sectionRaw = item.rawValue
                } label: {
                    HStack(spacing: 10) {
                        Text(String(format: "%02d", index + 1))
                            .font(.caption2).foregroundColor(Theme.secondary)
                        Image(systemName: item.icon).frame(width: 20)
                        Text(item.rawValue)
                        Spacer()
                        Text("\(count(for: item))").font(.caption).foregroundColor(Theme.secondary)
                    }
                    .foregroundColor(section == item ? Theme.accent : Theme.text.opacity(0.85))
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(section == item ? Theme.accent.opacity(0.14) : Color.clear)
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }
            Spacer(minLength: 24)
        }
        .padding(.vertical, 8)
        .padding(.bottom, 360) // 键盘弹出时可滚动避让
        }
        .background(.ultraThinMaterial)
    }

    private var topNav: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SettingsSection.allCases) { item in
                    Button {
                        sectionRaw = item.rawValue
                    } label: {
                        Label(item.rawValue, systemImage: item.icon)
                            .font(.subheadline)
                            .foregroundColor(section == item ? .black : Theme.text)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .background(section == item ? Theme.accent : Theme.card)
                            .cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
    }

    private func count(for section: SettingsSection) -> Int {
        switch section {
        case .vod: return store.allCMSSources.count
        case .live: return store.allLiveSources.count
        case .danmaku: return store.allDanmakuSources.count
        case .cloud: return store.allCloudSources.count
        default: return 0
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch section {
                case .vod:
                    sourceCard(title: "点播源（苹果CMS）",
                               note: "首页分类、推荐与聚合搜索来自启用的点播源。导入 TVBox 配置会自动添加 CMS 站点。",
                               sources: filtered(store.allCMSSources), addType: .tvbox)
                case .live:
                    sourceCard(title: "直播源（M3U）",
                               note: "直播页频道来自启用的直播源，TVBox 配置的 lives 也会导入到这里。",
                               sources: filtered(store.allLiveSources), addType: .live)
                case .danmaku:
                    sourceCard(title: "弹幕源",
                               note: "填弹弹play兼容 API 地址（可带 token 路径，如 https://host/87654321），或 TVBox 弹幕模板地址。TVBox 配置里的 danmaku 字段导入时会自动加到这里；本地代理模板（127.0.0.1）在 iOS 上不可用，请换成你自己的弹幕 API。",
                               sources: filtered(store.allDanmakuSources), addType: .danmaku)
                case .cloud:
                    cloudSection
                case .playback:
                    playbackSection
                case .appearance:
                    appearanceSection
                case .about:
                    aboutSection
                }
            }
            .padding(16)
            .padding(.bottom, 360) // 键盘弹出时可滚动避让
        }
    }



    private var appearanceSection: some View {
                card(title: "外观", note: "主题色、深浅模式与海报样式，修改后立即生效并保存。") {
                    Text("主题色").foregroundColor(Theme.text)
                    HStack(spacing: 14) {
                        ForEach(Array([("green", "竹绿", Color(red: 0.16, green: 0.85, blue: 0.55)),
                                 ("pink", "粉色", Color(red: 1.0, green: 0.42, blue: 0.62)),
                                 ("blue", "蓝色", Color(red: 0.25, green: 0.62, blue: 1.0)),
                                 ("purple", "紫色", Color(red: 0.66, green: 0.45, blue: 1.0)),
                                 ("orange", "橙色", Color(red: 1.0, green: 0.58, blue: 0.20)),
                                 ("red", "红色", Color(red: 1.0, green: 0.32, blue: 0.32))].enumerated()), id: \.offset) { _, item in
                            Button {
                                accentName = item.0; appearance.bump()
                            } label: {
                                VStack(spacing: 5) {
                                    Circle().fill(item.2).frame(width: 38, height: 38)
                                        .overlay(Circle().stroke(Color.white,
                                            lineWidth: accentName == item.0 ? 3 : 0))
                                    Text(item.1).font(.caption)
                                        .foregroundColor(accentName == item.0 ? Theme.accent : Theme.secondary)
                                }
                                .frame(minWidth: 48, minHeight: 64)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        Text("深浅模式").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { appearanceMode },
                            set: { appearanceMode = $0; appearance.bump() })) {
                            Text("深色").tag("dark")
                            Text("浅色").tag("light")
                            Text("跟随系统").tag("system")
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 300)
                    }
                    HStack {
                        Text("海报大小").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { gridMin },
                            set: { gridMin = $0; appearance.bump() })) {
                            Text("紧凑").tag(76.0)
                            Text("标准").tag(88.0)
                            Text("大图").tag(104.0)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 300)
                    }
                    Divider().background(Theme.text.opacity(0.1))
                    Text("应用图标").foregroundColor(Theme.text)
                    HStack(spacing: 10) {
                        ForEach(Array([("蓝猫", nil as String?), ("青蛙", "AppIconFrog"), ("蓝马", "AppIconHorse"), ("橘猫", "AppIconOrange"), ("羊驼", "AppIconAlpaca"), ("奶牛", "AppIconCow")].enumerated()), id: \.offset) { _, item in
                            Button(item.0) {
                                if UIApplication.shared.supportsAlternateIcons {
                                    UIApplication.shared.setAlternateIconName(item.1) { _ in }
                                }
                            }
                            .font(.caption).foregroundColor(Theme.accent)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(.thinMaterial).cornerRadius(9)
                        }
                    }
                    Text("开机画面").foregroundColor(Theme.text)
                    TextField("开机文字（例如：CatTV 陪你看剧）", text: $splashText)
                        .foregroundColor(Theme.text)
                        .padding(10).background(.thinMaterial).cornerRadius(9)
                    Picker("开机样式", selection: $splashStyle) {
                        Text("奶牛大图").tag("cow")
                        Text("简洁文字").tag("text")
                        Text("关闭").tag("off")
                    }.pickerStyle(.segmented)
                }
    }


    private var playbackSection: some View {
                card(title: "播放", note: nil) {
                    Toggle("弹幕默认开启", isOn: $danmakuDefaultOn).foregroundColor(Theme.text)
                    Toggle("自动连播下一集（预留）", isOn: $autoNext).foregroundColor(Theme.text)
                    Text("手势：双击左右快退/快进 10 秒，长按 2 倍速，横滑调进度，左半屏竖滑调亮度，右半屏竖滑调音量。播放器支持画中画小窗口与全屏。")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
    }


    private var aboutSection: some View {
                card(title: "关于", note: nil) {
                    HStack(spacing: 12) {
                        CowLogo(size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("CatTV").font(.headline).foregroundColor(Theme.text)
                            Text("开发者：FeiXiaofei").font(.caption).foregroundColor(Theme.secondary)
                        }
                        Spacer()
                        Text("2.0.0").foregroundColor(Theme.secondary)
                    }
                    Link(destination: URL(string: "https://github.com/Xiaofeiya520")!) {
                        HStack(spacing: 8) {
                            Image(systemName: "link")
                            Text("GitHub：github.com/Xiaofeiya520")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }
                        .foregroundColor(Theme.accent)
                        .padding(12).background(.thinMaterial).cornerRadius(10)
                    }
                    Link(destination: URL(string: "https://github.com/Xiaofeiya520/CatTV-iOS")!) {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                            Text("CatTV-iOS 源码仓库")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }
                        .foregroundColor(Theme.accent)
                        .padding(12).background(.thinMaterial).cornerRadius(10)
                    }
                    Text("CatTV iOS 版不内置任何片源，所有内容来自你自己添加的源。请只添加你有权使用的源。")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
    }

    private var cloudSection: some View {
        card(title: "网盘源", note: "单独分类，不混在点播源里。WebDAV/Alist 可直接浏览播放；阿里云盘/夸克需账号登录授权，CatTV 不能代登录，只能保存分享链接并提示限制。") {
            if let refreshMessage = refreshMessage {
                Text(refreshMessage).font(.caption).foregroundColor(Theme.accent)
            }
            Picker("网盘类型", selection: $cloudKind) {
                Text("WebDAV").tag("webdav")
                Text("Alist").tag("alist")
                Text("阿里云盘").tag("aliyun")
                Text("夸克网盘").tag("quark")
            }.pickerStyle(.segmented)
            TextField("名称（例如：家里 NAS）", text: $cloudName)
                .foregroundColor(Theme.text).padding(10).background(.thinMaterial).cornerRadius(9)
            TextField(cloudKind == "webdav" ? "地址 https://用户名:密码@主机/路径" : "地址 / 分享链接", text: $cloudURL)
                .autocapitalization(.none).disableAutocorrection(true)
                .foregroundColor(Theme.text).padding(10).background(.thinMaterial).cornerRadius(9)
            Button("添加网盘源") {
                let name = cloudName.trimmingCharacters(in: .whitespaces)
                store.sources.append(MediaSource(
                    name: name.isEmpty ? cloudKindName(cloudKind) : name,
                    url: cloudURL.trimmingCharacters(in: .whitespaces),
                    type: .cloud, note: cloudKind))
                refreshMessage = "已添加网盘源「\(name.isEmpty ? cloudKindName(cloudKind) : name)」，已经加进去了。"
                cloudName = ""; cloudURL = ""
            }
            .foregroundColor(Theme.accent)
            .disabled(cloudURL.trimmingCharacters(in: .whitespaces).isEmpty)
            if store.allCloudSources.isEmpty {
                Text("还没有网盘源").foregroundColor(Theme.secondary).font(.subheadline)
            }
            ForEach(store.allCloudSources) { source in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Image(systemName: "icloud.fill").foregroundColor(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name).foregroundColor(Theme.text)
                            Text("\(cloudKindName(source.note)) · \(source.url)")
                                .font(.caption2).foregroundColor(Theme.secondary).lineLimit(1)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { source.enabled },
                            set: { store.setEnabled(source, $0) })).labelsHidden()
                        Button { editing = source } label: {
                            Text("编辑").font(.caption).foregroundColor(Theme.secondary)
                        }.buttonStyle(.plain)
                        Button { store.delete(source) } label: {
                            Image(systemName: "trash").foregroundColor(.red.opacity(0.8))
                        }.buttonStyle(.plain)
                    }
                    CloudBrowseView(source: source)
                }
                .padding(.vertical, 8)
                Divider().background(Theme.text.opacity(0.07))
            }
        }
    }

    private func filtered(_ sources: [MediaSource]) -> [MediaSource] {
        keyword.isEmpty ? sources : sources.filter {
            $0.name.localizedCaseInsensitiveContains(keyword) ||
            $0.url.localizedCaseInsensitiveContains(keyword)
        }
    }

    private func card<Content: View>(title: String, note: String?,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).foregroundColor(Theme.text)
            if let note = note {
                Text(note).font(.caption).foregroundColor(Theme.secondary)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
        .cornerRadius(14)
    }

    private func sourceCard(title: String, note: String, sources: [MediaSource],
                            addType: SourceType) -> some View {
        card(title: title, note: note) {
            if addType == .tvbox {
                HStack(spacing: 10) {
                    Image(systemName: store.sourceLocked ? "lock.fill" : "lock.open")
                        .foregroundColor(store.sourceLocked ? Theme.accent : Theme.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("锁定当前源").foregroundColor(Theme.text)
                        Text(store.currentCMS.map { "当前：\($0.name)" } ?? "还没有当前源")
                            .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { store.sourceLocked },
                        set: { locked in
                            store.sourceLocked = locked
                            if locked, let current = store.currentCMS {
                                store.selectedCMSID = current.id
                            }
                        })).labelsHidden()
                }
                .padding(.vertical, 4)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary)
                TextField("搜索源（名称或地址）", text: $keyword)
                    .autocapitalization(.none).disableAutocorrection(true)
                    .foregroundColor(Theme.text)
                Button {
                    self.addType = addType
                    showingAdd = true
                } label: {
                    Label("添加", systemImage: "plus.circle.fill").foregroundColor(Theme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.bg).cornerRadius(10)
            if let refreshMessage = refreshMessage {
                Text(refreshMessage).font(.caption).foregroundColor(Theme.accent)
            }
            if sources.isEmpty {
                Text(keyword.isEmpty ? "还没有源，点右上角「添加」" : "没有匹配的源")
                    .foregroundColor(Theme.secondary).font(.subheadline)
            }
            // 按 JSON 配置分组折叠展示，手动添加单独一组
            ForEach(groupedSources(sources), id: \.key) { group in
                groupHeader(group)
                if isExpanded(group.key) {
                    ForEach(group.sources) { source in
                        sourceRow(source)
                        Divider().background(Theme.text.opacity(0.07))
                    }
                }
            }
        }
    }

    private struct SourceGroup {
        var key: String
        var subscription: SourceSubscription?
        var sources: [MediaSource]
    }

    private func groupedSources(_ sources: [MediaSource]) -> [SourceGroup] {
        var groups: [SourceGroup] = []
        let manual = sources.filter { $0.subscriptionID == nil }
        if !manual.isEmpty {
            groups.append(SourceGroup(key: "manual", subscription: nil, sources: manual))
        }
        for sub in store.subscriptions {
            let members = sources.filter { $0.subscriptionID == sub.id }
            if !members.isEmpty {
                groups.append(SourceGroup(key: sub.id.uuidString, subscription: sub, sources: members))
            }
        }
        // 分组记录已删但源还挂着旧 id 的，归入未分组
        let known = Set(store.subscriptions.map { $0.id })
        let orphan = sources.filter { $0.subscriptionID != nil && !known.contains($0.subscriptionID!) }
        if !orphan.isEmpty {
            groups.append(SourceGroup(key: "orphan", subscription: nil, sources: orphan))
        }
        return groups
    }

    private func isExpanded(_ key: String) -> Bool {
        !keyword.isEmpty || expandedGroups.contains(key)
    }

    private func groupHeader(_ group: SourceGroup) -> some View {
        let sub = group.subscription
        let allEnabled = group.sources.allSatisfy { $0.enabled }
        return HStack(spacing: 10) {
            Button {
                if expandedGroups.contains(group.key) { expandedGroups.remove(group.key) }
                else { expandedGroups.insert(group.key) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded(group.key) ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundColor(Theme.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sub?.name ?? "手动添加").font(.subheadline).bold()
                            .foregroundColor(Theme.text).lineLimit(1)
                        Text(groupSubtitle(group))
                            .font(.caption2).foregroundColor(Theme.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let sub = sub, !sub.url.isEmpty {
                Button(store.refreshingSubscriptions.contains(sub.id) ? "更新中" : "更新") {
                    Task { refreshMessage = await store.refreshSubscription(sub) }
                }
                .font(.caption).foregroundColor(Theme.accent)
                .padding(.horizontal, 6).padding(.vertical, 10)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .disabled(store.refreshingSubscriptions.contains(sub.id))
            }
            Toggle("", isOn: Binding(
                get: { allEnabled },
                set: { enabled in
                    if let sub = sub { store.setSubscriptionEnabled(sub, enabled) }
                    else { group.sources.forEach { store.setEnabled($0, enabled) } }
                })).labelsHidden()
            if let sub = sub {
                Menu {
                    Button {
                        Task { refreshMessage = await store.refreshSubscription(sub) }
                    } label: { Label("立即更新", systemImage: "arrow.clockwise") }
                    Button(role: .destructive) {
                        store.deleteSubscription(sub, deleteSources: true)
                    } label: { Label("删除整组（含源）", systemImage: "trash") }
                    Button {
                        store.deleteSubscription(sub, deleteSources: false)
                    } label: { Label("解散分组（保留源）", systemImage: "folder") }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundColor(Theme.secondary)
                        .padding(8).contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 10)
        .background(Theme.bg.opacity(0.55))
        .cornerRadius(10)
    }

    private func groupSubtitle(_ group: SourceGroup) -> String {
        var parts = ["\(group.sources.count) 个源"]
        let stale = group.sources.filter { $0.stale }.count
        if stale > 0 { parts.append("\(stale) 个已失效") }
        if let sub = group.subscription {
            if sub.url.isEmpty { parts.append("文本导入") }
            else if sub.autoUpdate { parts.append("自动更新") }
            if let updated = sub.lastUpdated {
                let formatter = DateFormatter()
                formatter.dateFormat = "MM-dd HH:mm"
                parts.append("更新于 \(formatter.string(from: updated))")
            }
            if let error = sub.lastError { parts.append("上次更新失败") ; _ = error }
        }
        return parts.joined(separator: " · ")
    }

    private func sourceRow(_ source: MediaSource) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(source.name).foregroundColor(Theme.text).lineLimit(1)
                    if source.id == store.selectedCMSID {
                        Text(store.sourceLocked ? "当前·已锁定" : "当前")
                            .font(.caption2).bold().foregroundColor(Theme.accent)
                    }
                    if source.stale {
                        Text("已失效").font(.caption2).bold().foregroundColor(.orange)
                    }
                    if let ok = testResults[source.id] {
                        Text(ok ? "可用" : "不可用")
                            .font(.caption2).bold()
                            .foregroundColor(ok ? Theme.accent : .red)
                    }
                    if !source.enabled {
                        Text("已禁用").font(.caption2).foregroundColor(Theme.secondary)
                    }
                }
                Text(source.url).font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { store.setEnabled(source, $0) }))
                .labelsHidden()
            Button(testing.contains(source.id) ? "测试中" : "测试") {
                testing.insert(source.id)
                Task {
                    let ok = await SourceTester.test(source)
                    await MainActor.run {
                        testResults[source.id] = ok
                        testing.remove(source.id)
                    }
                }
            }
            .font(.caption).foregroundColor(Theme.accent)
            .padding(.horizontal, 6).padding(.vertical, 12)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            Button("编辑") { editing = source }
                .font(.caption).foregroundColor(Theme.text.opacity(0.85))
                .padding(.horizontal, 6).padding(.vertical, 12)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            Button(role: .destructive) { store.delete(source) } label: {
                Image(systemName: "trash").font(.caption)
                    .padding(10).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
        .padding(.leading, 18)
        .contentShape(Rectangle())
    }
}

struct EditSourceView: View {
    var source: MediaSource
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var name: String
    @State private var url: String

    init(source: MediaSource) {
        self.source = source
        _name = State(initialValue: source.name)
        _url = State(initialValue: source.url)
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(source.type.rawValue)) {
                    TextField("名称", text: $name)
                    TextField("地址", text: $url)
                        .autocapitalization(.none).disableAutocorrection(true)
                }
            }
            .navigationTitle("编辑源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        var updated = source
                        updated.name = name
                        updated.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.update(updated)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .preferredColorScheme(Theme.mode == "light" ? .light : (Theme.mode == "system" ? nil : .dark))
    }
}

struct AddSourceView: View {
    var initialType: SourceType = .tvbox
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var name = ""
    @State private var url = ""
    @State private var type: SourceType = .tvbox
    @State private var importing = false
    @State private var message: String?
    @State private var configName = ""
    @State private var autoUpdate = true
    @State private var successMessage: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("源类型")) {
                    Picker("类型", selection: $type) {
                        ForEach(SourceType.allCases.filter { $0 != .cloud }) { t in Text(t.rawValue).tag(t) }
                    }.pickerStyle(.segmented)
                }
                if type == .tvbox {
                    Section(header: Text("TVBox / FongMi JSON 接口"),
                            footer: Text("给配置起个名字，导入的源会按这个名字分组折叠展示，不会全部平铺。支持一行一个 JSON 链接批量导入；开启自动更新后，启动时会自动重新拉取合并，失效站点会标记。也可以直接粘贴 JSON 文本（文本导入不能自动更新）。type=1 苹果CMS 站点可选；lives 导入直播源；danmaku 导入弹幕源；JS/JAR 跳过并计数。")) {
                        TextField("配置名称（例如：单仓聚合）", text: $configName)
                        ZStack(alignment: .topLeading) {
                            if url.isEmpty {
                                Text("JSON 链接，一行一个").foregroundColor(.secondary)
                                    .padding(.top, 8).padding(.leading, 5)
                            }
                            TextEditor(text: $url).frame(height: 56)
                                .autocapitalization(.none).disableAutocorrection(true)
                        }
                        Toggle("自动更新（JSON 链接）", isOn: $autoUpdate)
                        Button(importing ? "导入中…" : "导入配置") {
                            Task { await importTVBox() }
                        }.disabled(importing || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let message = message {
                            Text(message).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                } else {
                    Section(header: Text("源信息"), footer: Text(footerText)) {
                        TextField("名称（例如：我的源）", text: $name)
                        TextField("地址 https://…", text: $url)
                            .autocapitalization(.none)
                            .keyboardType(.URL)
                            .disableAutocorrection(true)
                    }
                }
            }
            .alert("添加成功", isPresented: Binding(
                get: { successMessage != nil },
                set: { if !$0 { successMessage = nil } })) {
                Button("完成") {
                    successMessage = nil
                    presentationMode.wrappedValue.dismiss()
                }
                Button("继续添加", role: .cancel) { successMessage = nil }
            } message: {
                Text(successMessage ?? "")
            }
            .navigationTitle("添加源")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { type = initialType }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if type != .tvbox {
                        Button("保存") {
                            store.add(name: name, url: url, type: type)
                            successMessage = "已添加 1 个\(type.rawValue)源「\(name.isEmpty ? url : name)」，已经加进去了。"
                        }.disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .preferredColorScheme(Theme.mode == "light" ? .light : (Theme.mode == "system" ? nil : .dark))
    }

    private var footerText: String {
        switch type {
        case .cms: return "填苹果CMS JSON API 地址，例如 https://example.com/api.php/provide/vod/"
        case .live: return "填 M3U 直播列表地址，例如 https://example.com/live.m3u"
        case .danmaku: return "填弹弹play兼容 API 地址，可带 token 路径，例如 https://example.com/87654321；也支持含 {name}/{episode} 的弹幕模板地址。"
        case .tvbox: return ""
        case .cloud: return "网盘源请到设置→网盘源单独添加"
        }
    }

    private func importTVBox() async {
        importing = true; message = nil
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        // 一行一个 JSON 链接批量导入；以 { 开头视为粘贴 JSON 文本
        let links = trimmed.hasPrefix("{") ? [] :
            trimmed.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        var lines: [String] = []
        if links.isEmpty {
            do {
                let result = try await TVBoxService.load(input: trimmed)
                let outcome = store.applySubscription(
                    name: configName, url: "", autoUpdate: false, result: result)
                lines.append("导入完成：共 \(outcome.total) 个源（新增 \(outcome.added)），跳过 \(result.skipped) 个 JS/JAR/XML 站点，已按配置名分组。")
            } catch {
                lines.append("导入失败：\(error.localizedDescription)，请检查 JSON 文本。")
            }
        } else {
            for (index, link) in links.enumerated() {
                let name: String
                if links.count == 1 {
                    name = configName
                } else if configName.trimmingCharacters(in: .whitespaces).isEmpty {
                    name = ""
                } else {
                    name = "\(configName) \(index + 1)"
                }
                do {
                    let result = try await TVBoxService.load(input: link)
                    let outcome = store.applySubscription(
                        name: name, url: link, autoUpdate: autoUpdate, result: result)
                    lines.append("「\(name.isEmpty ? link : name)」导入完成：共 \(outcome.total) 个源（新增 \(outcome.added)，失效 \(outcome.stale)），跳过 \(result.skipped) 个。")
                } catch {
                    lines.append("「\(link)」导入失败：\(error.localizedDescription)")
                }
            }
            lines.append("到首页右上角切换站点，分类和主页推荐会自动加载。")
        }
        message = lines.joined(separator: "\n")
        importing = false
        if !lines.contains(where: { $0.contains("导入失败") }) {
            successMessage = lines.joined(separator: "\n")
        }
    }
}
