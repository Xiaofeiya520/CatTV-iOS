import SwiftUI
import AVKit
import UIKit
import ImageIO

// MARK: - 主题 / 外观（v2.8）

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
    /// 主题色名 -> 十六进制（播放器 HTML 用）
    static func accentHex(_ name: String) -> String {
        switch name {
        case "pink": return "#ff6b9e"
        case "blue": return "#409eff"
        case "purple": return "#a873ff"
        case "orange": return "#ff9433"
        case "red": return "#ff5252"
        default: return "#29d98c"
        }
    }
    static var accentName: String {
        UserDefaults.standard.string(forKey: "cattv.appearance.accent") ?? "green"
    }
    /// 播放器主题色：可单独选，默认跟随全局主题色
    static var playerAccentName: String {
        let v = UserDefaults.standard.string(forKey: "cattv.player.accent") ?? "follow"
        return v == "follow" ? accentName : v
    }
    static var playerAccentHex: String { accentHex(playerAccentName) }
    static var playerAccent: Color {
        switch playerAccentName {
        case "pink": return Color(red: 1.0, green: 0.42, blue: 0.62)
        case "blue": return Color(red: 0.25, green: 0.62, blue: 1.0)
        case "purple": return Color(red: 0.66, green: 0.45, blue: 1.0)
        case "orange": return Color(red: 1.0, green: 0.58, blue: 0.20)
        case "red": return Color(red: 1.0, green: 0.32, blue: 0.32)
        default: return Color(red: 0.16, green: 0.85, blue: 0.55)
        }
    }
    /// 海报入场动画：gravity 重力掉落 / blackhole 黑洞散开 / blocks 方块堆叠 / off 关闭
    static var posterEntrance: String {
        UserDefaults.standard.string(forKey: "cattv.appearance.posterEntrance") ?? "gravity"
    }
    static let score = Color(red: 1.0, green: 0.72, blue: 0.25)
    static var secondary: Color { text.opacity(0.68) } // 浅色深字、深色白字，海报下方小字也看得清
    static var posterRadius: CGFloat { 16 } // 大圆角海报卡，柔和不棱角突出
    static var gridMin: CGFloat {
        let v = UserDefaults.standard.double(forKey: "cattv.appearance.gridMin3")
        return v > 0 ? min(max(CGFloat(v), 88), 132) : 104
    }
    /// v2.2 全部海报大小统一：所有海报墙（推荐/分类/豆瓣/搜索/继续观看/相关推荐）
    /// 共用同一列数与同一格宽，不再一处 8 列一处 11 列
    static var posterColumns: Int { UIScreen.main.bounds.width > 700 ? 8 : 3 }
    static var posterGrid: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14), count: posterColumns)
    }
    /// 横滑行（继续观看/相关推荐）卡宽与网格格宽一致
    static var posterCellWidth: CGFloat {
        let width = UIScreen.main.bounds.width
        let cols = CGFloat(posterColumns)
        return max(96, (width - 32 - 14 * (cols - 1)) / cols)
    }
    /// 叠摞卡（片库/收藏/历史/继续观看）：与海报墙格子统一大小，不再放大
    static var stackedPosterWidth: CGFloat { posterCellWidth }
}

/// 全局背景：素净纯色（v2.2 去掉粉粉渐变光斑，深浅色都素）
struct GlassBackground: View {
    var body: some View {
        Theme.bg.ignoresSafeArea()
    }
}

extension View {
    /// 液态玻璃卡片：毛玻璃 + 高光描边 + 柔影
    func liquidGlass(cornerRadius: CGFloat = 16) -> some View {
        // iPhone 上毛玻璃实时模糊是滑动卡顿主因：改半透明纯色，观感接近；
        // iPad 性能足，保留真毛玻璃
        self.background {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    (Theme.isLight ? Color.white.opacity(0.55) : Color.white.opacity(0.10))
                } else {
                    Rectangle().fill(.ultraThinMaterial)
                }
            }
            .background(Theme.isLight ? Color.white.opacity(0.35) : Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            // 不加 shadow：海报墙几百张卡带阴影向下滚动必卡，液态玻璃靠毛玻璃+高光边
    }
}

/// 外观设置变更时递增 revision，根视图据此重建以即时生效
final class AppearanceStore: ObservableObject {
    @Published var revision = 0
    func bump() { revision += 1 }
}

/// 海报入场动画只播一次（同一部片本会话内不重复播，滚动不跳动）
enum PosterEntranceStore {
    static var seen: Set<String> = []
    static func reset() { seen.removeAll() }
}

/// 海报展开预览（点海报右上角展开图标，滑回原位关闭）
struct PosterPreviewData: Identifiable, Equatable {
    var id: String { name + "|" + pic }
    var name: String
    var pic: String
    var remarks: String
    var year: String
    var typeName: String
    var score: String
    var item: VodItem? = nil
}

/// 当前应用图标对应的图片：换图标后资源加载占位图/开机图/Logo 跟着换
enum CurrentAppIcon {
    /// 用户更换图标时保存的选择（开机画面以此为准，不依赖系统 alternateIconName 是否已同步）
    static var savedName: String? {
        let saved = UserDefaults.standard.string(forKey: "cattv.currentIconName")
        if saved == "primary" { return nil }
        return saved ?? UIApplication.shared.alternateIconName
    }
    static func save(_ name: String?) {
        UserDefaults.standard.set(name ?? "primary", forKey: "cattv.currentIconName")
    }
    static var thumbName: String {
        switch savedName {
        case "AppIconFrog": return "IconThumbFrog"
        case "AppIconHorse": return "IconThumbHorse"
        case "AppIconOrange": return "IconThumbOrange"
        case "AppIconAlpaca": return "IconThumbAlpaca"
        case "AppIconCow": return "IconThumbCow"
        default: return "IconThumbBlueCat"
        }
    }
    static var image: UIImage? {
        UIImage(named: thumbName)
            ?? savedName.flatMap { UIImage(named: $0) }
            ?? UIImage(named: "AppIcon")
    }
}

struct AppIconLogo: View {
    var size: CGFloat = 34
    @State private var iconRevision = 0
    var body: some View {
        Group {
            if let icon = CurrentAppIcon.image {
                Image(uiImage: icon).resizable().scaledToFill()
                    .frame(width: size, height: size).clipped().cornerRadius(size * 0.22)
            } else {
                Image(systemName: "play.tv.fill").font(.system(size: size * 0.7)).foregroundColor(Theme.accent)
            }
        }
        .id(iconRevision)
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("cattv.iconChanged"))) { _ in
            iconRevision += 1
        }
    }
}

// MARK: - 根视图（iPad 侧边栏 / iPhone 底部 Tab）

enum AppTab: String, CaseIterable, Identifiable {
    case home = "首页"
    case search = "搜索"
    case live = "直播"
    case mine = "我的"
    case settings = "设置"
    var id: String { rawValue }
    var label: String { self == .mine ? "片库" : rawValue }
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .live: return "tv.fill"
        case .mine: return "books.vertical.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// GitHub 新版本信息（启动自动检查与关于页手动检查共用）
struct AppUpdateInfo: Identifiable {
    let localVersion: String
    let remoteVersion: String
    let downloadURL: URL
    var id: String { remoteVersion }
}

enum AppUpdateChecker {
    static var localVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private static func versionParts(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.filter { $0.isNumber }) ?? 0 }
    }

    private static func isNewerVersion(_ remote: String, than local: String) -> Bool {
        let r = versionParts(remote), l = versionParts(local)
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    /// 有新版返回更新信息；已是最新返回 nil；网络/解析失败抛错（自动检查时静默忽略）。
    static func fetchLatestUpdate() async throws -> AppUpdateInfo? {
        let local = localVersion
        // 最新版本号写在仓库 project.yml；下载链接取最新 Release 的 IPA
        let ymlURL = URL(string: "https://raw.githubusercontent.com/Xiaofeiya520/CatTV-iOS/main/project.yml")!
        var req = URLRequest(url: ymlURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        let (data, _) = try await URLSession.shared.data(for: req)
        let text = String(decoding: data, as: UTF8.self)
        var remoteVersion: String?
        for line in text.split(separator: "\n") where line.contains("MARKETING_VERSION") {
            let parts = line.split(separator: "\"")
            if parts.count >= 2 { remoteVersion = String(parts[1]) }
        }
        guard let remote = remoteVersion, !remote.isEmpty else {
            throw NSError(domain: "CatTVUpdate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "没读到最新版本号，请稍后再试。"])
        }
        guard isNewerVersion(remote, than: local) else { return nil }

        var downloadURL = URL(string: "https://github.com/Xiaofeiya520/CatTV-iOS/releases/latest")!
        if let apiURL = URL(string: "https://api.github.com/repos/Xiaofeiya520/CatTV-iOS/releases/latest") {
            var apiReq = URLRequest(url: apiURL)
            apiReq.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            apiReq.timeoutInterval = 15
            if let (apiData, _) = try? await URLSession.shared.data(for: apiReq),
               let obj = try? JSONSerialization.jsonObject(with: apiData) as? [String: Any],
               let assets = obj["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String, name.hasSuffix(".ipa"),
                       let link = asset["browser_download_url"] as? String,
                       let url = URL(string: link) {
                        downloadURL = url
                        break
                    }
                }
            }
        }
        return AppUpdateInfo(localVersion: local, remoteVersion: remote, downloadURL: downloadURL)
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
    @Namespace private var navPill
    @State private var showSplash = UserDefaults.standard.string(forKey: "cattv.splash.style") != "off"
    @AppStorage("cattv.appearance.mode") private var appearanceMode = "dark"
    // 海报展开预览：滑回原位关闭
    @State private var posterPreview: PosterPreviewData?
    @State private var previewDragY: CGFloat = 0
    @State private var previewClosing = false
    @State private var previewPlayItem: VodItem?
    // 启动自动检查新版本：有新版才弹窗，没有/失败都不提示
    @State private var availableUpdate: AppUpdateInfo?
    // 一起看影视同步：底部入口进房后自动打开房主影片
    @ObservedObject private var watchManager = WatchTogetherManager.shared
    @State private var watchPlayItem: VodItem?
    @State private var watchEpisodeName = ""
    @State private var showWatchTogether = false // 底部导航一起看（原月亮按钮位置）
    @State private var didAutoCheckUpdate = false

    var body: some View {
        ZStack(alignment: .bottom) {
            tabContent
            // 只保留一个导航栏
            if !keyboardVisible && !playerPresented {
                capsuleNav
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: keyboardVisible)
        .animation(.easeInOut(duration: 0.22), value: playerPresented)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("cattv.posterPreview"))) { note in
            guard let info = note.userInfo as? [String: String] else { return }
            previewDragY = 0; previewClosing = false
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                let playItem = VodItem(
                    id: info["id"] ?? "", name: info["name"] ?? "",
                    pic: info["pic"] ?? "", remarks: info["remarks"] ?? "",
                    year: info["year"] ?? "", area: info["area"] ?? "",
                    actor: info["actor"] ?? "", director: info["director"] ?? "",
                    content: info["content"] ?? "", typeName: info["typeName"] ?? "",
                    playFrom: info["playFrom"] ?? "", playURL: info["playURL"] ?? "",
                    score: info["score"] ?? "", lang: info["lang"] ?? "",
                    duration: info["duration"] ?? "",
                    sourceName: info["sourceName"] ?? "",
                    sourceURL: info["sourceURL"] ?? "")
                posterPreview = PosterPreviewData(
                    name: playItem.name, pic: playItem.pic,
                    remarks: playItem.remarks, year: playItem.year,
                    typeName: playItem.typeName, score: playItem.score,
                    item: playItem)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("cattv.playerPresented"))) { note in
            playerPresented = (note.object as? Bool) ?? false
        }
        .overlay {
            if showSplash {
                ZStack {
                    GlassBackground()
                    VStack(spacing: 16) {
                        if UserDefaults.standard.string(forKey: "cattv.splash.style") != "text",
                           let icon = CurrentAppIcon.image {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 200, height: 200).cornerRadius(40)
                        }
                        Text(UserDefaults.standard.string(forKey: "cattv.splash.text") ?? "CatTV")
                            .font(.title2.bold()).foregroundColor(Theme.text)
                    }
                }
                .transition(.opacity)
            }
        }
        .overlay {
            if let preview = posterPreview {
                posterPreviewView(preview)
                    .transition(.opacity)
            }
        }
        .fullScreenCover(item: $previewPlayItem) { playItem in
            NavigationView {
                if !playItem.sourceURL.isEmpty || !playItem.playURL.isEmpty {
                    DetailView(item: playItem,
                               source: sourceForItem(playItem, fallback: store.currentCMS))
                } else {
                    ResolvedPlayView(item: playItem, fallbackSource: store.currentCMS)
                }
            }
            .navigationViewStyle(.stack)
            .environmentObject(appearance)
        }
        .task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            withAnimation { showSplash = false }
        }
        .fullScreenCover(item: $watchPlayItem) { playItem in
            NavigationView {
                ResolvedPlayView(item: playItem, fallbackSource: store.currentCMS,
                                 initialEpisodeName: watchEpisodeName)
            }
            .navigationViewStyle(.stack)
            .environmentObject(appearance)
        }
        .onChange(of: watchManager.autoOpenTitle) { film in
            guard let film = film, !film.isEmpty else { return }
            let episode = watchManager.autoOpenEpisode
            watchManager.consumeAutoOpen()
            // 先关掉一起看弹层再打开播放页，否则两个弹层冲突会被系统挡住
            showWatchTogether = false
            posterPreview = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                openWatchFilm(title: film, episode: episode)
            }
        }
        .sheet(isPresented: $showWatchTogether) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Spacer()
                    Button { showWatchTogether = false } label: {
                        Image(systemName: "xmark").font(.subheadline)
                            .foregroundColor(Theme.text)
                            .frame(width: 36, height: 36).liquidGlass(cornerRadius: 18)
                    }
                    .buttonStyle(.plain)
                }
                WatchTogetherEntryView()
                Spacer(minLength: 0)
            }
            .padding(18)
            .background(.ultraThinMaterial)
            .environmentObject(appearance)
        }
        .alert(item: $availableUpdate) { update in
            Alert(
                title: Text("发现新版本"),
                message: Text("CatTV v\(update.remoteVersion) 已发布（当前 v\(update.localVersion)）。下载的是未签名 IPA，需要自签安装。"),
                primaryButton: .default(Text("下载")) {
                    UIApplication.shared.open(update.downloadURL)
                },
                secondaryButton: .cancel(Text("稍后")))
        }
        .task { await autoCheckForUpdate() }
        .environmentObject(appearance) // 不用 .id 重建：观察 appearance 的页面当帧刷新文字颜色，保留页面与滚动
        .background(GlassBackground())
        .preferredColorScheme(appearanceMode == "light" ? .light : (appearanceMode == "system" ? nil : .dark))
        .task { store.autoRefreshSubscriptions() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { store.autoRefreshSubscriptions() }
        }
    }

    /// 一起看影视同步：自动打开房主影片（按片名在源里找），进度由房间状态继续对齐
    private func openWatchFilm(title: String, episode: String) {
        let item = VodItem(id: "watch|" + title, name: title, pic: watchManager.hostPic, remarks: "",
                           year: "", area: "", actor: "", director: "", content: "",
                           typeName: "", playFrom: "", playURL: "")
        if let current = watchPlayItem, current.name != title {
            // 房主换片：先关旧播放页再开新片
            watchPlayItem = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                watchEpisodeName = episode
                watchPlayItem = item
                watchManager.confirmAutoOpened()
            }
        } else if watchPlayItem == nil {
            watchEpisodeName = episode
            watchPlayItem = item
            watchManager.confirmAutoOpened()
        } else {
            watchManager.confirmAutoOpened()
        }
    }

    /// 启动后自动检查一次（v4.3）：等开机画面结束再查，有新版弹窗；已最新或检查失败都不打扰
    private func autoCheckForUpdate() async {
        guard !didAutoCheckUpdate else { return }
        didAutoCheckUpdate = true
        try? await Task.sleep(nanoseconds: 1_600_000_000)
        do {
            if let update = try await AppUpdateChecker.fetchLatestUpdate() {
                availableUpdate = update
            }
        } catch {
            // 自动检查失败静默，不弹窗
        }
    }

    /// 海报展开预览：海报放大居中，上下滑动松手滑回原位关闭，点背景也关闭
    private func posterPreviewView(_ preview: PosterPreviewData) -> some View {
        ZStack {
            Color.black.opacity(previewClosing ? 0 : 0.72)
                .ignoresSafeArea()
                .onTapGesture { closePosterPreview() }
            VStack(spacing: 14) {
                PosterImage(urlString: preview.pic)
                    .frame(width: min(280, UIScreen.main.bounds.width - 72), height: min(280, UIScreen.main.bounds.width - 72) * 1.4)
                    .clipped().cornerRadius(22)
                    .overlay(RoundedRectangle(cornerRadius: 22)
                        .stroke(Color.white.opacity(0.35), lineWidth: 1))
                    .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
                Text(preview.name).font(.title3.bold()).foregroundColor(.white)
                    .multilineTextAlignment(.center).lineLimit(2)
                Text([preview.year, preview.typeName, preview.remarks,
                      preview.score.isEmpty || preview.score == "0" ? "" : "评分 \(preview.score)"]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline).foregroundColor(.white.opacity(0.75))
                Button {
                    guard let playItem = preview.item else { return }
                    posterPreview = nil
                    previewDragY = 0
                    previewClosing = false
                    previewPlayItem = playItem
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill").font(.headline)
                        Text("立即观看").font(.headline)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 34).padding(.vertical, 13)
                    .background(.ultraThinMaterial)
                    .background(Color.white.opacity(0.18))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(
                        LinearGradient(colors: [Color.white.opacity(0.75),
                                                Color.white.opacity(0.15)],
                                       startPoint: .topLeading,
                                       endPoint: .bottomTrailing), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("立即观看")
                Label("上下滑动滑回原位", systemImage: "chevron.up.chevron.down")
                    .font(.caption).foregroundColor(.white.opacity(0.6))
            }
            .padding(24)
            .liquidGlass(cornerRadius: 28)
            .scaleEffect(previewClosing ? 0.55 : 1 - min(abs(previewDragY) / 900, 0.25))
            .opacity(previewClosing ? 0 : 1 - min(abs(previewDragY) / 520, 0.6))
            .offset(y: previewDragY)
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        if abs(value.translation.height) > abs(value.translation.width) {
                            previewDragY = value.translation.height
                        }
                    }
                    .onEnded { value in
                        if abs(value.translation.height) > 90
                            || abs(value.predictedEndTranslation.height) > 180 {
                            closePosterPreview(direction: value.translation.height >= 0 ? 1 : -1)
                        } else {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                                previewDragY = 0
                            }
                        }
                    }
            )
        }
    }

    private func closePosterPreview(direction: CGFloat = 1) {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            previewClosing = true
            previewDragY = direction * 640
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
            posterPreview = nil
            previewDragY = 0
            previewClosing = false
        }
    }

    private var sidebar: some View {
        VStack(spacing: 6) {
            Button { tab = .home } label: { AppIconLogo(size: 40) }
                .buttonStyle(.plain).padding(.vertical, 12)
                .accessibilityLabel("返回首页")
            ForEach([AppTab.home, .search, .live, .mine]) { t in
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
                Text(t.label).font(.caption2)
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
        let compact = sizeClass != .regular
        return HStack(spacing: compact ? 6 : 10) {
          HStack(spacing: 4) {
            ForEach(AppTab.allCases.filter { $0 != .search }) { t in
                let selected = tab == t
                Button {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { tab = t }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: t.icon).font(.system(size: 17, weight: .medium))
                            .scaleEffect(selected ? 1.08 : 1)
                        if selected {
                            Text(t.label).font(.subheadline.bold()).lineLimit(1).fixedSize()
                                .transition(.opacity.combined(with: .move(edge: .leading)))
                        }
                    }
                    .foregroundColor(selected ? (Theme.isLight ? .white : .black) : (Theme.isLight ? Color.black.opacity(0.78) : Color.white.opacity(0.88)))
                    .frame(width: selected ? (compact ? 82 : 104) : (compact ? 40 : 48), height: 50)
                    .background {
                        if selected {
                            Capsule().fill(Theme.isLight ? Color.black : Color.white)
                                .matchedGeometryEffect(id: "navPill", in: navPill)
                        }
                    }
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
              withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { tab = .search }
          } label: {
              HStack(spacing: 6) {
                  Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
                  if tab == .search { Text("搜索").font(.subheadline.bold()).transition(.opacity.combined(with: .move(edge: .leading))) }
              }
              .foregroundColor(tab == .search ? (Theme.isLight ? .white : .black) : (Theme.isLight ? Color.black.opacity(0.78) : Color.white.opacity(0.88)))
              .frame(width: tab == .search ? (compact ? 82 : 104) : (compact ? 48 : 62), height: 50)
              .background {
                  if tab == .search {
                      Capsule().fill(Theme.isLight ? Color.black : Color.white)
                          .matchedGeometryEffect(id: "searchPill", in: navPill)
                  }
              }
              .clipShape(Capsule()).contentShape(Capsule())
          }
          .buttonStyle(.plain)
          .padding(6)
          .background(.ultraThinMaterial)
          .background(Theme.isLight ? Color.white.opacity(0.85) : Color.black.opacity(0.72))
          .clipShape(Capsule())
          .overlay(Capsule().stroke(Theme.isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.28), lineWidth: 1))
          .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
          // 一起看（原月亮按钮位置，v4.7）：深浅切换在设置→外观里
          Button {
              showWatchTogether = true
          } label: {
              ZStack(alignment: .topTrailing) {
                  // 无色透明液态玻璃一起看图标：不带任何颜色
                  ZStack {
                      Circle().fill(.ultraThinMaterial)
                      Circle()
                          .fill(LinearGradient(
                              colors: [Color.white.opacity(0.35), Color.white.opacity(0.02)],
                              startPoint: .top, endPoint: .center))
                      Image(systemName: "person.2.fill")
                          .font(.system(size: 19, weight: .semibold))
                          .foregroundColor(Theme.text)
                  }
                  .frame(width: 46, height: 46)
                  .overlay(Circle().stroke(Theme.isLight ? Color.black.opacity(0.12) : Color.white.opacity(0.45), lineWidth: 1))
                  .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                  .frame(width: compact ? 56 : 68, height: 62)
                  if watchManager.inRoom {
                      Circle().fill(Theme.text).frame(width: 10, height: 10)
                          .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                          .offset(x: -10, y: 8)
                  }
              }
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .background(.ultraThinMaterial)
          .clipShape(Capsule())
          .overlay(Capsule().stroke(Theme.isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.28), lineWidth: 1))
          .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
          .accessibilityLabel("一起看")
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: tab)
    }

    @ViewBuilder
    private var tabContent: some View {
        // 首页常驻保活：切 tab 不销毁 HomeView，主页推荐/分类行不会消失重拉
        ZStack {
            // 不透明底色：切换深浅色时上层页面背景短暂透明，
            // 没有底色会透出底下常驻的首页，画面闪烁串页
            Theme.bg.ignoresSafeArea()
            HomeView()
                .opacity(tab == .home ? 1 : 0)
                .allowsHitTesting(tab == .home)
            if tab != .home {
                view(for: tab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.bg.ignoresSafeArea())
            }
        }
    }

    @ViewBuilder
    private func view(for t: AppTab) -> some View {
        switch t {
        case .home: HomeView()
        case .search: SearchView(onBack: { tab = .home })
        case .live: LiveView()
        case .mine: MineView()
        case .settings: SettingsView()
        }
    }
}


// MARK: - 拉取源选择面板（参考 CatTV 源切换界面思路，独立实现：分组/搜索/锁定/点选重拉）

struct SourcePickerView: View {
    @EnvironmentObject var appearance: AppearanceStore
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var keyword = ""

    private var groups: [(name: String, sources: [MediaSource])] {
        var result: [(String, [MediaSource])] = []
        // 显示全部点播源（含已禁用/已失效），不然导入成功却显示 0/0 空白
        let filtered = store.allCMSSources.filter {
            keyword.isEmpty || $0.name.localizedCaseInsensitiveContains(keyword)
                || $0.url.localizedCaseInsensitiveContains(keyword)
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
                        Label("全部源", systemImage: "lock.fill")
                            .font(.caption).foregroundColor(Theme.accent)
                    }
                }
                .padding(12)
                .liquidGlass(cornerRadius: 14)
                .padding(.horizontal, 16).padding(.top, 16)
                HStack(spacing: 12) {
                    Button {
                        store.selectAllCMS()
                    } label: {
                        Label("全部选取", systemImage: "checkmark.circle")
                            .font(.subheadline.bold())
                            .foregroundColor(Theme.text)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(.ultraThinMaterial).clipShape(Capsule())
                            .overlay(Capsule().stroke(LinearGradient(
                                colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.sourceLocked)
                    .opacity(store.sourceLocked ? 0.45 : 1)
                    Text("已选 \(store.selectedCMSSources.count) / \(store.allCMSSources.count) 个源")
                        .font(.caption).foregroundColor(Theme.secondary)
                    Spacer()
                    Button {
                        store.deselectAllCMS()
                    } label: {
                        Label("取消全部", systemImage: "xmark.circle")
                            .font(.subheadline.bold())
                            .foregroundColor(Theme.text)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(.ultraThinMaterial).clipShape(Capsule())
                            .overlay(Capsule().stroke(LinearGradient(
                                colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.sourceLocked || store.selectedCMSSources.isEmpty)
                    .opacity(store.sourceLocked || store.selectedCMSSources.isEmpty ? 0.45 : 1)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                List {
                    if groups.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(store.allCMSSources.isEmpty
                                 ? "还没有点播源" : "没有匹配的源")
                                .font(.headline).foregroundColor(Theme.text)
                            if store.allCMSSources.isEmpty && !store.sources.isEmpty {
                                Text("已导入的源里没有点播源：直播 \(store.allLiveSources.count) 个、弹幕 \(store.allDanmakuSources.count) 个。点播源需要 type=1 苹果CMS 站点，请到设置里重新导入 JSON 配置。")
                                    .font(.subheadline).foregroundColor(Theme.secondary)
                            } else if store.allCMSSources.isEmpty {
                                Text("到设置里导入 JSON 配置或添加苹果CMS源后，这里会显示。")
                                    .font(.subheadline).foregroundColor(Theme.secondary)
                            }
                        }
                        .padding(.vertical, 12)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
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
                                            Text("已失效·点选恢复").font(.caption2).foregroundColor(.orange)
                                        } else if !src.enabled {
                                            Text("已禁用·点选启用").font(.caption2).foregroundColor(.orange)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(store.sourceLocked)
                                .opacity(store.sourceLocked ? 0.45 : 1)
                                .listRowBackground(Color.clear.liquidGlass(cornerRadius: 12)
                                    .padding(.vertical, 2))
                                .listRowSeparator(.hidden)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        store.delete(src)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                Button {
                    store.sourceLocked.toggle()
                } label: {
                    Label(store.sourceLocked ? "取消全部源设定" : "设定全部源",
                          systemImage: store.sourceLocked ? "lock.open" : "lock.fill")
                        .foregroundColor(Theme.text)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .liquidGlass(cornerRadius: 14)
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
            AppIconLogo(size: 72)
            Text(text).foregroundColor(Theme.secondary).multilineTextAlignment(.center)
            Text("到「设置」里添加你自己的源").font(.footnote).foregroundColor(Theme.secondary)
        }.padding()
    }
}

final class PosterCache {
    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()
    /// 常见图床小图地址升级高清：TMDB w500→original、豆瓣 s_ratio→l_ratio、
    /// 查询参数宽度放大；升级地址失败时回退原地址，不会没图
    static func hdCandidates(_ urlString: String) -> [String] {
        var upgraded = urlString
        for small in ["/w92/", "/w154/", "/w185/", "/w342/", "/w500/", "/w780/"] {
            upgraded = upgraded.replacingOccurrences(of: small, with: "/original/")
        }
        upgraded = upgraded.replacingOccurrences(of: "s_ratio_poster", with: "l_ratio_poster")
        upgraded = upgraded.replacingOccurrences(of: "m_ratio_poster", with: "l_ratio_poster")
        upgraded = upgraded.replacingOccurrences(of: "/small/", with: "/large/")
        upgraded = upgraded.replacingOccurrences(of: "_small.", with: "_large.")
        if var comps = URLComponents(string: upgraded), comps.queryItems != nil {
            comps.queryItems = comps.queryItems?.map { item in
                if ["w", "width", "h", "height"].contains(item.name.lowercased()) {
                    return URLQueryItem(name: item.name, value: "1600")
                }
                return item
            }
            if let rebuilt = comps.string { upgraded = rebuilt }
        }
        return upgraded == urlString ? [urlString] : [upgraded, urlString]
    }
    static func load(_ urlString: String, maxPixel: Int = 360) async -> UIImage? {
        // 高清/普通分开缓存：横幅大图不能被海报墙 480px 版本污染变模糊
        let key = "\(urlString)#\(maxPixel)" as NSString
        if let cached = shared.object(forKey: key) { return cached }
        let candidates = maxPixel >= 1000 ? hdCandidates(urlString) : [urlString]
        for candidate in candidates {
            if let image = await loadOne(candidate, maxPixel: maxPixel) {
                shared.setObject(image, forKey: key)
                return image
            }
        }
        return nil
    }
    private static func loadOne(_ urlString: String, maxPixel: Int) async -> UIImage? {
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
        // 海报墙降采样 480px 滚动不卡；横幅传大尺寸保清晰
        var image: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                image = UIImage(cgImage: cg)
            }
        }
        if image == nil { image = UIImage(data: data) }
        return image
    }
}

struct PosterImage: View {
    var urlString: String
    var maxPixel: Int = 360
    @State private var image: UIImage?
    var body: some View {
        // 固定容器裁剪：scaledToFill 的图片不能撑大/溢出海报格压住标题
        Color.clear
            .overlay(
                Group {
                    if let image = image {
                        Image(uiImage: image).resizable().interpolation(.high).antialiased(true).scaledToFill()
                    } else {
                        Color.clear.liquidGlass(cornerRadius: 12).overlay(AppIconLogo(size: 34))
                    }
                }
            )
            .clipped()
        .task(id: "\(urlString)#\(maxPixel)") {
            if let cached = PosterCache.shared.object(forKey: "\(urlString)#\(maxPixel)" as NSString) {
                image = cached
            } else {
                image = await PosterCache.load(urlString, maxPixel: maxPixel)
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
    @EnvironmentObject var appearance: AppearanceStore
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
    // 继续观看叠加一摞：当前在最前，左右拉动把当前送到后面/拉回前一张
    @State private var continueIndex = 0
    @State private var continueDragX: CGFloat = 0
    @State private var continuePlayRecord: WatchRecord?
    // 继续观看点击散开/拉开全部，收起回叠加（跟片库收藏一样）
    @State private var continueExpanded = false
    @State private var showClearContinueConfirm = false
    @State private var sectionRefreshCounters: [String: Int] = [:]
    @State private var refreshingSections: Set<String> = []
    @State private var bannerState: [VodItem] = []

    private var source: MediaSource? { store.currentCMS }
    private var isListMode: Bool { searching || selectedCategory != nil }
    private var bannerItems: [VodItem] {
        // 横幅单独保存：点某个分区刷新只换该分区，不连带换横幅
        if !bannerState.isEmpty { return bannerState }
        return Array(recommend.filter { !$0.pic.isEmpty }.prefix(5))
    }

    var body: some View {
        NavigationView {
            // 源胶囊始终悬浮右上角；内容层必须撑满全屏，
            // 否则没选取源时 Spacer 在 ZStack 里会缩成中间一小块与胶囊重叠
            ZStack(alignment: .topTrailing) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                topBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            } else {
                // 热播剧集缓存先显示，再后台刷新；刷新不清空，已有内容一直保留
                if recommend.isEmpty { loadHomeCache() }
                if !loading { await reloadHome() }
            }
        }
        .onChange(of: store.selectedCMSIDs) { _ in
            // 多源选取变化：不清空旧推荐/分类行，新内容回来再替换，避免主页消失
            selectedCategory = nil; keyword = ""; searching = false
            errorText = nil
            if recommend.isEmpty { loadHomeCache() }
            Task { await reloadHome(force: true) }
        }
        .onChange(of: scenePhase) { phase in
            // 回前台只在完全没内容时重试，不反复刷掉已有推荐
            if phase == .active && !loading && recommend.isEmpty && sections.isEmpty {
                loadHomeCache()
                if recommend.isEmpty { Task { await reloadHome() } }
            }
        }
    }

    private var sourceCapsuleTitle: String {
        let selected = store.selectedCMSSources
        if selected.isEmpty { return "选源" }
        if selected.count > 1 { return "\(selected.count)源" }
        return selected[0].name
    }

    // 顶部：已删除顶部分类行，只保留多源选择悬浮按钮；搜索在单独导航（v3.3）
    private var topBar: some View {
        Button { showSourcePicker = true } label: {
                HStack(spacing: 5) {
                    if loading { ProgressView().scaleEffect(0.8).tint(Theme.accent) }
                    Image(systemName: store.sourceLocked ? "lock.fill" : "server.rack")
                        .foregroundColor(store.sourceLocked ? Theme.accent : Theme.secondary)
                    Text(sourceCapsuleTitle)
                        .font(.caption).fontWeight(.semibold)
                        .foregroundColor(Theme.text).lineLimit(1)
                        .frame(maxWidth: 110, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.secondary)
                }
                .padding(.horizontal, 11).padding(.vertical, 7)
                .liquidGlass(cornerRadius: 16)
                .contentShape(Capsule())
            }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .padding(.top, 10)
        .padding(.trailing, 14)
    }

    @ViewBuilder
    private var content: some View {
        if store.cmsSources.isEmpty {
            EmptySourceView(text: "还没有点播源")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.selectedCMSSources.isEmpty {
            // 大空状态：全屏居中，顶部留出源胶囊位置，不重叠
            VStack(spacing: 16) {
                AppIconLogo(size: 84)
                Text("还没有选取源")
                    .font(.title3).fontWeight(.semibold)
                    .foregroundColor(Theme.text)
                Text("已导入 \(store.cmsSources.count) 个源，选取后自动加载")
                    .font(.subheadline).foregroundColor(Theme.secondary)
                    .multilineTextAlignment(.center)
                Button("选取源") { showSourcePicker = true }
                    .font(Font.subheadline.weight(.bold)).foregroundColor(.black)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(Theme.accent).clipShape(Capsule())
            }
            .padding(.horizontal, 32)
            .padding(.top, 56)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loading && recommend.isEmpty && listItems.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(Theme.accent)
                Text("加载中…").foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText = errorText, recommend.isEmpty, listItems.isEmpty {
            VStack(spacing: 12) {
                Text(errorText).foregroundColor(Theme.secondary)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await reloadHome() } }.foregroundColor(Theme.accent)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isListMode {
            listContent
        } else {
            homeContent
        }
    }

    // 推荐主页：横幅 + 继续观看（原位置）+ 热播剧集 + 分类横排
    private var homeContent: some View {
        ScrollView {
            // LazyVStack：分区滚到才建，向下滚动不一次性建全部海报卡
            LazyVStack(alignment: .leading, spacing: 26) {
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
                // 刷新中由右上角源按钮的转圈提示，不再留占位空白把海报顶下去
                if !bannerItems.isEmpty {
                    banner
                }
                // 继续观看固定在原来的位置：横幅下方、热播剧集和分类行之前，不被顶走
                if !history.records.isEmpty {
                    continueWatching
                }
                // 热播剧集常驻显示：加载出来后不消失，分类行回来也不顶掉它
                if !recommend.isEmpty {
                    posterRow(title: "热播剧集", items: recommend,
                              moreCategory: CMSCategory(id: "热播剧集", name: "热播剧集"),
                              onRefresh: { Task { await refreshSection("热播剧集") } },
                              isRefreshing: refreshingSections.contains("热播剧集"))
                } else if loading {
                    sectionHeader(title: "热播剧集",
                                  moreCategory: CMSCategory(id: "热播剧集", name: "热播剧集"),
                                  onRefresh: { Task { await refreshSection("热播剧集") } },
                              isRefreshing: refreshingSections.contains("热播剧集"))
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8).tint(Theme.accent)
                        Text("热播剧集加载中…").font(.caption).foregroundColor(Theme.secondary)
                    }
                }
                ForEach(sections, id: \.title) { section in
                    posterRow(title: section.title, items: section.items,
                              moreCategory: CMSCategory(id: section.title, name: section.title),
                              onRefresh: { Task { await refreshSection(section.title) } },
                              isRefreshing: refreshingSections.contains(section.title))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 150) // 胶囊导航避让，最后一排不被挡
        }
    }

    private var banner: some View {
        // MarcoMovie 式独立实现：大海报占上半屏全幅、片名居中、
        // 液态玻璃「立即观看」按钮（点击播放）、底部轮播点
        let bannerHeight: CGFloat = sizeClass == .regular ? 540 : min(440, UIScreen.main.bounds.width * 1.12)
        return ZStack(alignment: .bottom) {
            TabView(selection: $bannerIndex) {
                ForEach(Array(bannerItems.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        ZStack {
                            PosterImage(urlString: item.pic, maxPixel: 2400)
                                .frame(maxWidth: .infinity)
                                .frame(height: bannerHeight)
                                .clipped()
                            LinearGradient(colors: [.clear, .black.opacity(0.25), .black.opacity(0.88)],
                                           startPoint: .center, endPoint: .bottom)
                            VStack(spacing: 12) {
                                Spacer()
                                Text(item.name)
                                    .font(.system(size: sizeClass == .regular ? 40 : 30, weight: .bold))
                                    .foregroundColor(.white)
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                    .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                                HStack(spacing: 8) {
                                    if !item.score.isEmpty && item.score != "0" && item.score != "0.0" {
                                        Text(item.score).foregroundColor(Theme.score).fontWeight(.bold)
                                    }
                                    Text([item.year, item.typeName, item.area, item.remarks]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .foregroundColor(.white.opacity(0.9)).lineLimit(1)
                                }
                                .font(.subheadline)
                                HStack(spacing: 8) {
                                    Image(systemName: "play.fill").font(.headline)
                                    Text("立即观看").font(.headline)
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 34).padding(.vertical, 13)
                                .background(.ultraThinMaterial)
                                .background(Color.white.opacity(0.18))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(LinearGradient(colors: [Color.white.opacity(0.75), Color.white.opacity(0.15)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                                .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 28)
                            .padding(.bottom, 42)
                        }
                        .frame(height: bannerHeight)
                        .clipped()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: bannerHeight)
            HStack(spacing: 7) {
                ForEach(bannerItems.indices, id: \.self) { i in
                    Circle()
                        .fill(i == bannerIndex ? Color.white : Color.white.opacity(0.4))
                        .frame(width: i == bannerIndex ? 9 : 7,
                               height: i == bannerIndex ? 9 : 7)
                }
            }
            .padding(.bottom, 16)
        }
        .frame(height: bannerHeight)
        .clipped()
        .cornerRadius(20)
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.10)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            guard bannerItems.count > 1 else { return }
            withAnimation { bannerIndex = (bannerIndex + 1) % bannerItems.count }
        }
    }

    /// 继续观看当前下标（删除/记录变化后钳制在范围内）
    private var continueCurrentIndex: Int {
        min(max(continueIndex, 0), max(history.records.count - 1, 0))
    }

    /// 叠加顺序：当前在最前，后面依次是下一部……拉到最后循环回第一部
    private var orderedContinueRecords: [WatchRecord] {
        guard !history.records.isEmpty else { return [] }
        let start = continueCurrentIndex
        return Array(history.records[start...]) + Array(history.records[..<start])
    }

    private var continueWatching: some View {
        // 继续观看叠加成一摞：当前在最前、后面的露边叠在后面；
        // 左右拉动当前卡片看后面的；点击散开全部，收起回叠加
        let cardWidth = Theme.stackedPosterWidth
        let cardHeight = cardWidth * 1.5 + 36
        let visible = Array(orderedContinueRecords.prefix(4))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("继续观看").font(.title3.bold()).foregroundColor(Theme.text)
                Text("\(history.records.count) 部").font(.caption).foregroundColor(Theme.secondary)
                Spacer()
                Button {
                    showClearContinueConfirm = true
                } label: {
                    Text("清空")
                        .font(.subheadline).foregroundColor(Theme.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .liquidGlass(cornerRadius: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空继续观看")
                if continueExpanded {
                    Button {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                            continueExpanded = false
                        }
                    } label: {
                        Label("收起", systemImage: "chevron.up")
                            .font(.subheadline).foregroundColor(Theme.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .liquidGlass(cornerRadius: 18)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("左右拉动 · 点击散开")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
            }
            if continueExpanded {
                expandedContinueGrid
            } else {
            ZStack(alignment: .topLeading) {
                ForEach(Array(visible.enumerated().reversed()), id: \.element.id) { depth, record in
                    continueCard(record, isCurrent: depth == 0)
                        .frame(width: cardWidth, height: cardHeight, alignment: .top)
                        .scaleEffect(1 - CGFloat(depth) * 0.025, anchor: .topLeading)
                        .rotationEffect(.degrees(depth == 0
                            ? Double(continueDragX / 28)
                            : Double(depth) * 2.2),
                            anchor: .bottomLeading)
                        .offset(x: depth == 0 ? continueDragX : CGFloat(depth) * 26,
                                y: CGFloat(depth) * 7)
                        .opacity(depth >= 3 ? 0.55 : 1)
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 5)
                        .zIndex(Double(visible.count - depth))
                        .allowsHitTesting(depth == 0)
                }
                // 首页继续观看叠摞卡不显示删除×；删除走点击散开后长按海报，
                // 全部清空用标题旁的「清空」键
            }
            .frame(width: cardWidth + 78, height: cardHeight + 21, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .center)
            if history.records.count > 1 {
                Text("\(continueCurrentIndex + 1) / \(history.records.count)")
                    .font(.caption).foregroundColor(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            }
        }
        .background(
            Group {
                if let record = continuePlayRecord {
                    NavigationLink(
                        destination: ResolvedPlayView(
                            item: VodItem(id: record.vodID, name: record.name, pic: record.pic,
                                          remarks: record.remarks, year: "", area: "", actor: "",
                                          director: "", content: "", typeName: "",
                                          playFrom: "", playURL: ""),
                            fallbackSource: record.sourceURL.isEmpty ? nil
                                : MediaSource(name: record.sourceName, url: record.sourceURL, type: .cms),
                            initialEpisodeURL: record.episodeURL,
                            initialEpisodeName: record.episodeName),
                        isActive: Binding(
                            get: { continuePlayRecord != nil },
                            set: { if !$0 { continuePlayRecord = nil } })
                    ) { EmptyView() }
                    .hidden()
                }
            }
        )
        .onChange(of: history.records.count) { count in
            if continueIndex >= count { continueIndex = max(0, count - 1) }
            if count == 0 { continueExpanded = false }
            continueDragX = 0
        }
        .confirmationDialog("清空继续观看？", isPresented: $showClearContinueConfirm,
                            titleVisibility: .visible) {
            Button("清空全部", role: .destructive) {
                continueDragX = 0
                continueIndex = 0
                continueExpanded = false
                history.clear()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除全部 \(history.records.count) 条观看记录，历史播放也会一并清空。")
        }
    }

    /// 继续观看散开：全部海报网格（液态玻璃卡），点海报播放，收起回叠加
    private var expandedContinueGrid: some View {
        LazyVGrid(columns: Theme.posterGrid, spacing: 18) {
            ForEach(history.records, id: \.id) { record in
                continueCard(record, isCurrent: false)
                    .contentShape(Rectangle())
                    .onTapGesture { continuePlayRecord = record }
                    .contextMenu {
                        Button(role: .destructive) {
                            continueDragX = 0
                            history.remove(record)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func continueCard(_ record: WatchRecord, isCurrent: Bool) -> some View {
        let card = VodCell(item: VodItem(id: record.vodID, name: record.name, pic: record.pic,
                                         remarks: "", year: "", area: "", actor: "",
                                         director: "", content: "",
                                         typeName: continueSubtitle(record),
                                         playFrom: "", playURL: ""),
                         animateEntrance: false)
            .frame(width: Theme.posterCellWidth)
            .overlay(alignment: .bottom) {
                if record.duration > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.25))
                            Rectangle().fill(Theme.accent)
                                .frame(width: geo.size.width *
                                       min(max(record.position / record.duration, 0), 1))
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 52)
                }
            }
        if isCurrent {
            card
                .contentShape(Rectangle())
                .onTapGesture {
                    // 点击散开/拉开全部（跟片库收藏一样），散开后点海报播放
                    if abs(continueDragX) < 8 {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                            continueExpanded = true
                        }
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 14)
                        .onChanged { value in
                            // 只认横向拉动，纵向交给主页滚动
                            if abs(value.translation.width) > abs(value.translation.height) {
                                continueDragX = value.translation.width
                            }
                        }
                        .onEnded { value in
                            let dx = value.translation.width
                            let predicted = value.predictedEndTranslation.width
                            let count = history.records.count
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                                continueDragX = 0
                                guard count > 1 else { return }
                                if dx < -55 || predicted < -110 {
                                    // 当前往后拉到一摞后面，下一部到最前
                                    continueIndex = (continueCurrentIndex + 1) % count
                                } else if dx > 55 || predicted > 110 {
                                    continueIndex = (continueCurrentIndex - 1 + count) % count
                                }
                            }
                        }
                )
        } else {
            card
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

    private func sectionHeader(title: String, moreCategory: CMSCategory?,
                               onRefresh: (() -> Void)? = nil,
                               isRefreshing: Bool = false) -> some View {
        HStack {
            Text(title).font(.title3.bold()).foregroundColor(Theme.text)
                .lineLimit(1).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if moreCategory != nil, let onRefresh = onRefresh {
                Button { onRefresh() } label: {
                    HStack(spacing: 6) {
                        if isRefreshing {
                            ProgressView().scaleEffect(0.75).tint(Theme.accent)
                        }
                        Text(isRefreshing ? "刷新中" : "刷新")
                            .font(.subheadline).foregroundColor(Theme.accent)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .liquidGlass(cornerRadius: 18)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
            }
        }
    }

    private func posterRow(title: String, items: [VodItem], moreCategory: CMSCategory?,
                           onRefresh: (() -> Void)? = nil,
                           isRefreshing: Bool = false) -> some View {
        // 海报墙（图1圈起样式）：多源合并、海报比 v1.9 大一点、不显示源名
        // 手工分行代替 LazyVGrid：行高确定，滚动不跳动
        let columns = Theme.posterColumns
        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader(title: title, moreCategory: moreCategory, onRefresh: onRefresh, isRefreshing: isRefreshing)
            LazyVGrid(columns: Theme.posterGrid,
                      alignment: .leading, spacing: 18) {
                ForEach(Array(items.prefix(columns * 3))) { item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        VodCell(item: item)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // 分类 / 搜索列表
    private var listContent: some View {
        ScrollView {
            LazyVGrid(columns: Theme.posterGrid, spacing: 18) {
                ForEach(listItems) { item in
                    NavigationLink(destination: DetailView(item: item, source: sourceForItem(item, fallback: source))) {
                        VodCell(item: item)
                    }.buttonStyle(.plain)
                    .onAppear {
                        if item.id == listItems.last?.id { Task { await loadMore() } }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 58).padding(.bottom, 150)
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
        var sections: [CachedSection]? = []
        struct CachedSection: Codable {
            var title: String
            var items: [VodItem]
        }
    }
    private var cacheKey: String {
        "cattv.homeCache.multi." + store.selectedCMSSources.map { $0.url }.joined(separator: "|")
    }
    private func loadHomeCache() {
        // 先按当前选源找缓存，找不到用上次任意缓存顶上，主页不空白
        let keys = [cacheKey, "cattv.homeCache.last"]
        for key in keys {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let cache = try? JSONDecoder().decode(HomeCache.self, from: data),
                  !cache.recommend.isEmpty else { continue }
            if recommend.isEmpty { recommend = cache.recommend }
            if bannerState.isEmpty {
                bannerState = Array(cache.recommend.filter { !$0.pic.isEmpty }.prefix(5))
            }
            if sections.isEmpty, let cached = cache.sections, !cached.isEmpty {
                sections = cached.map { (title: $0.title, items: $0.items) }
            }
            return
        }
    }
    private func saveHomeCache() {
        guard !recommend.isEmpty else { return }
        let cache = HomeCache(
            recommend: Array(recommend.prefix(120)),
            sections: sections.map {
                HomeCache.CachedSection(title: $0.title, items: Array($0.items.prefix(60)))
            })
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: cacheKey)
            UserDefaults.standard.set(data, forKey: "cattv.homeCache.last")
        }
    }

    /// 单个源拉取（带分类回传）；tab 非 nil 时在该源分类里找对应分类，没有就跳过
    private func fetchOneSource(index: Int, src: MediaSource, page: Int, tab: String?)
        async -> (index: Int, items: [VodItem], pageCount: Int, ok: Bool, categories: [CMSCategory]) {
        do {
            let knownCats = sourceCategories[src.url]
            var catID: String? = nil
            if let tab = tab, let knownCats = knownCats {
                catID = categoryID(in: knownCats, forTab: tab)
                if catID == nil { return (index, [], 1, true, knownCats) }
            }
            let result = try await CMSService.fetch(base: src.url, page: page,
                                                    categoryID: catID, keyword: nil)
            if let tab = tab, knownCats == nil {
                guard let cid = categoryID(in: result.categories, forTab: tab) else {
                    return (index, [], 1, true, result.categories)
                }
                let retry = try await CMSService.fetch(base: src.url, page: page,
                                                       categoryID: cid, keyword: nil)
                return (index, taggedItems(retry.items, source: src),
                        retry.pageCount, true, result.categories)
            }
            return (index, taggedItems(result.items, source: src),
                    result.pageCount, true, result.categories)
        } catch {
            return (index, [], 1, false, [])
        }
    }

    /// 单源超时竞速：慢源/挂起源最多拖 7 秒，不拖住全部推荐
    private func fetchOneSourceTimed(index: Int, src: MediaSource, page: Int, tab: String?)
        async -> (index: Int, items: [VodItem], pageCount: Int, ok: Bool, categories: [CMSCategory]) {
        typealias R = (index: Int, items: [VodItem], pageCount: Int, ok: Bool, categories: [CMSCategory])
        return await withTaskGroup(of: R?.self) { group in
            group.addTask { await self.fetchOneSource(index: index, src: src, page: page, tab: tab) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? (index, [], 1, false, [])
        }
    }

    /// 多源并行拉取并合并；onPartial 在每个源回来时回调已合并结果（先到先显示）
    private func fetchMerged(page: Int, tab: String?,
                             onPartial: (([VodItem]) -> Void)? = nil)
        async -> (items: [VodItem], pageCount: Int, anySuccess: Bool) {
        let sources = store.selectedCMSSources
        // 限制并发：全部源时几十个源×6分区同时拉，iPhone 网络/内存会被打满全部超时
        var lists: [(Int, [VodItem])] = []
        var maxPage = 1; var anySuccess = false
        let chunkSize = 6
        var start = 0
        while start < sources.count {
            let chunk = Array(sources[start..<min(start + chunkSize, sources.count)])
            let chunkStart = start
            let results = await withTaskGroup(
                of: (index: Int, items: [VodItem], pageCount: Int, ok: Bool, categories: [CMSCategory]).self
            ) { group in
                for (offset, src) in chunk.enumerated() {
                    group.addTask {
                        await self.fetchOneSourceTimed(index: chunkStart + offset, src: src, page: page, tab: tab)
                    }
                }
                var collected: [(index: Int, items: [VodItem], pageCount: Int, ok: Bool, categories: [CMSCategory])] = []
                for await result in group { collected.append(result) }
                return collected
            }
            for result in results {
                lists.append((result.index, result.items))
                maxPage = max(maxPage, result.pageCount)
                if result.ok { anySuccess = true }
                if !result.categories.isEmpty {
                    sourceCategories[sources[result.index].url] = result.categories
                }
            }
            if let onPartial = onPartial {
                let mergedNow = mergeVodItems(lists.sorted { $0.0 < $1.0 }.map { $0.1 })
                if !mergedNow.isEmpty { onPartial(mergedNow) }
            }
            start += chunkSize
        }
        let ordered = lists.sorted { $0.0 < $1.0 }.map { $0.1 }
        return (mergeVodItems(ordered), maxPage, anySuccess)
    }

    private func nextRefreshPage(for section: String) -> Int {
        // 每个分区自己的刷新计数：点哪个只轮换哪个分区的页
        let next = (sectionRefreshCounters[section] ?? 0) + 1
        sectionRefreshCounters[section] = next
        return 2 + ((next - 1) % 6)
    }

    private func reloadHome(force: Bool = false, page: Int = 1) async {
        guard !store.selectedCMSSources.isEmpty, force || !loading else { return }
        homeGeneration += 1
        let generation = homeGeneration
        if recommend.isEmpty { loadHomeCache() }
        loading = true
        let hadRecommend = !recommend.isEmpty
        let hadSections = !sections.isEmpty
        // 先拉推荐（顺带拿到各源分类），再 5 个分类行并行拉，不再串行逐个等
        // 已有内容时刷新不清空：新结果全部回来（每源最多 7 秒）才替换
        // 没内容时先到先显示：哪个源先回来先上墙，不等最慢的源
        let recommendBinding = $recommend
        let generationBinding = $homeGeneration
        var merged = await fetchMerged(page: page, tab: nil) { partial in
            if !hadRecommend && generation == generationBinding.wrappedValue
                && partial.count > recommendBinding.wrappedValue.count {
                recommendBinding.wrappedValue = partial
            }
        }
        guard generation == homeGeneration else { return }
        if page > 1 && merged.items.isEmpty {
            // 后面的页拉不到就回第一页打乱，保证刷新有新内容
            merged = await fetchMerged(page: 1, tab: nil)
            guard generation == homeGeneration else { return }
        }
        if merged.anySuccess && !merged.items.isEmpty {
            if page > 1 {
                // 刷新换新：新一批直接替换并打乱，横幅5个大海报也跟着换
                recommend = merged.items.shuffled()
                bannerIndex = 0
            } else if hadRecommend && merged.items.count < recommend.count {
                // 热播剧集不消失：新结果比旧的少（慢源超时）时与旧内容合并，不缩水
                recommend = Array(mergeVodItems([merged.items, recommend]).prefix(160))
            } else {
                recommend = merged.items
            }
            if page == 1 || bannerState.isEmpty {
                bannerState = Array(recommend.filter { !$0.pic.isEmpty }.prefix(5))
                bannerIndex = 0
            }
            errorText = nil
        } else if recommend.isEmpty {
            errorText = "选取的源加载失败，检查源或换源重试"
        }
        saveHomeCache()
        var sectionResults: [String: [VodItem]] = [:]
        let sectionsBinding = $sections
        await withTaskGroup(of: (String, [VodItem]).self) { group in
            for tab in ["电影", "电视剧", "动漫", "综艺", "短剧"] {
                group.addTask {
                    let result = await self.fetchMerged(page: page, tab: tab) { partial in
                        if !hadSections && generation == generationBinding.wrappedValue {
                            var current = Dictionary(uniqueKeysWithValues:
                                sectionsBinding.wrappedValue.map { ($0.title, $0.items) })
                            if (current[tab]?.count ?? 0) < partial.count {
                                current[tab] = partial
                                sectionsBinding.wrappedValue =
                                    ["电影", "电视剧", "动漫", "综艺", "短剧"]
                                    .compactMap { t in current[t].map { (title: t, items: $0) } }
                            }
                        }
                    }
                    return (tab, result.items)
                }
            }
            for await (tab, items) in group {
                if !items.isEmpty { sectionResults[tab] = page > 1 ? items.shuffled() : items }
                // 分类行先到先上，不等全部 5 行
                if generation == self.homeGeneration {
                    let ordered = ["电影", "电视剧", "动漫", "综艺", "短剧"]
                        .compactMap { t -> (title: String, items: [VodItem])? in
                            if let fresh = sectionResults[t] { return (title: t, items: fresh) }
                            if hadSections,
                               let old = self.sections.first(where: { $0.title == t }) {
                                return old
                            }
                            return nil
                        }
                    if !ordered.isEmpty { self.sections = ordered }
                }
            }
        }
        guard generation == homeGeneration else { return }
        // 旧分类行保留：某个分类这次没拉回来不删掉整行
        if hadSections {
            let mergedSections = ["电影", "电视剧", "动漫", "综艺", "短剧"]
                .compactMap { t -> (title: String, items: [VodItem])? in
                    if let fresh = sectionResults[t] { return (title: t, items: fresh) }
                    return self.sections.first(where: { $0.title == t })
                }
            if !mergedSections.isEmpty { sections = mergedSections }
        }
        saveHomeCache()
        if generation == homeGeneration { loading = false }
    }

    /// 点哪个刷新只刷新对应区域：热播剧集只换热播剧集，
    /// 电影/电视剧/动漫/综艺/短剧只换自己那一行，横幅和其他分区不动
    private func refreshSection(_ title: String) async {
        guard !refreshingSections.contains(title),
              !store.selectedCMSSources.isEmpty else { return }
        refreshingSections.insert(title)
        defer { refreshingSections.remove(title) }
        let selectedURLs = store.selectedCMSSources.map { $0.url }
        let tab: String? = title == "热播剧集" ? nil : title
        var result = await fetchMerged(page: nextRefreshPage(for: title), tab: tab)
        if result.items.isEmpty {
            // 后面的页拉不到就回第一页打乱，保证该分区刷新有新内容
            result = await fetchMerged(page: 1, tab: tab)
        }
        // 刷新期间换了源就丢弃旧结果，避免串到新源页面
        guard store.selectedCMSSources.map({ $0.url }) == selectedURLs,
              !result.items.isEmpty else { return }
        let fresh = result.items.shuffled()
        if title == "热播剧集" {
            recommend = fresh
        } else if let index = sections.firstIndex(where: { $0.title == title }) {
            sections[index] = (title: title, items: fresh)
        } else {
            return
        }
        saveHomeCache()
    }

    private func reloadList() async {
        // 分类列表刷新不先清空旧列表，新结果回来再替换
        loading = true; page = 1
        if searching {
            let found = await AggregateSearch.search(keyword: keyword,
                                                     sources: store.selectedCMSSources)
            listItems = found
            pageCount = 1
            loading = false
            return
        }
        let result = await fetchMerged(page: 1, tab: selectedCategory)
        if !result.items.isEmpty || result.anySuccess {
            listItems = result.items
        }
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
    @EnvironmentObject var appearance: AppearanceStore // 海报下方文字跟随主题当帧刷新
    var item: VodItem
    var animateEntrance: Bool = true
    @State private var appeared: Bool
    init(item: VodItem, animateEntrance: Bool = true) {
        self.item = item
        self.animateEntrance = animateEntrance
        // 已播过入场/关闭入场/继续观看：首帧就稳定显示，不自动跳不闪
        let key = item.name + "|" + item.pic
        _appeared = State(initialValue: !animateEntrance
                          || UIDevice.current.userInterfaceIdiom == .phone
                          || Theme.posterEntrance == "off"
                          || PosterEntranceStore.seen.contains(key))
    }
    /// 入场动画种子：同一部片方向/延迟固定，不乱跳
    private var seed: Int {
        (item.id + item.name).unicodeScalars.reduce(0) { $0 + Int($1.value) }
    }
    private var entranceDelay: Double { Double(seed % 6) * 0.05 }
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
                            Text(item.score).font(.caption2.bold()).foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Theme.score).cornerRadius(8)
                        }
                        Spacer()
                    }.padding(5)
                }
            }
            .overlay(alignment: .topLeading) {
                Button {
                    NotificationCenter.default.post(
                        name: Notification.Name("cattv.posterPreview"), object: nil,
                        userInfo: ["id": item.id, "name": item.name, "pic": item.pic,
                                   "remarks": item.remarks, "year": item.year,
                                   "area": item.area, "actor": item.actor,
                                   "director": item.director, "content": item.content,
                                   "typeName": item.typeName, "playFrom": item.playFrom,
                                   "playURL": item.playURL, "score": item.score,
                                   "lang": item.lang, "duration": item.duration,
                                   "sourceName": item.sourceName,
                                   "sourceURL": item.sourceURL])
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.isLight ? .black.opacity(0.75) : .white)
                        .frame(width: 32, height: 32)
                        .liquidGlass(cornerRadius: 16)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(2)
                .accessibilityLabel("展开海报")
            }
            Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.tail)
                .foregroundColor(Theme.text) // 全部文字跟随主题：浅色深字、深色白字
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .center)
            // 不显示源的名字；固定行高，卡片高度一致不跳动
            Text([item.year, item.typeName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                .minimumScaleFactor(0.75)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .center)
        }
        .padding(8)
        .liquidGlass(cornerRadius: 20)
        .contentShape(Rectangle())
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : entranceScale)
        .rotationEffect(.degrees(appeared ? 0 : entranceRotation))
        .offset(x: appeared ? 0 : entranceOffset.width,
                y: appeared ? 0 : entranceOffset.height)
        .onAppear {
            let key = item.name + "|" + item.pic
            if !animateEntrance || Theme.posterEntrance == "off"
                || PosterEntranceStore.seen.contains(key) {
                appeared = true
                return
            }
            PosterEntranceStore.seen.insert(key)
            let animation: Animation
            switch Theme.posterEntrance {
            case "blackhole":
                animation = .spring(response: 0.62, dampingFraction: 0.72)
                    .delay(entranceDelay)
            case "blocks":
                animation = .spring(response: 0.42, dampingFraction: 0.9)
                    .delay(entranceDelay * 1.6)
            default: // gravity 重力掉落
                animation = .spring(response: 0.38, dampingFraction: 0.85)
                    .delay(entranceDelay)
            }
            withAnimation(animation) { appeared = true }
        }
    }
}
extension VodCell {
    /// 三种入场动画的起始姿态（独立实现）
    var entranceScale: CGFloat {
        switch Theme.posterEntrance {
        case "blackhole": return 0.08
        case "blocks": return 0.72
        default: return 0.96
        }
    }
    var entranceRotation: Double {
        switch Theme.posterEntrance {
        case "blackhole": return seed % 2 == 0 ? 170 : -170
        case "blocks": return 0
        default: return seed % 2 == 0 ? -2 : 2
        }
    }
    var entranceOffset: CGSize {
        switch Theme.posterEntrance {
        case "blackhole":
            // 从黑洞中心散开：起始位置朝随机方向收拢
            return CGSize(width: CGFloat(seed % 161) - 80,
                          height: CGFloat(seed % 121) - 60)
        case "blocks":
            // 方块堆叠：从下方一格格叠上来
            return CGSize(width: 0, height: 96)
        default:
            // 重力掉落：从上方掉下来带回弹
            return CGSize(width: 0, height: -56)
        }
    }
}

// MARK: - 搜索（单独导航页，无最近搜索）

struct SearchView: View {
    var onBack: (() -> Void)? = nil
    @EnvironmentObject var appearance: AppearanceStore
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
                .liquidGlass(cornerRadius: 24)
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
                        LazyVGrid(columns: Theme.posterGrid, spacing: 18) {
                            ForEach(results) { item in
                                NavigationLink(destination: DetailView(
                                    item: item,
                                    source: sourceForItem(item, fallback: store.currentCMS))) {
                                    VodCell(item: item)
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(16).padding(.bottom, 150)
                    }
                }
            }
            .background(GlassBackground())
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        focused = false
                        onBack?()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.left").font(.headline)
                            Text("返回")
                        }
                        .foregroundColor(Theme.accent)
                        .frame(minWidth: 64, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回首页")
                }
            }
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


// MARK: - 我的（收藏 + 历史播放；本地下载已删除）

struct MineView: View {
    @EnvironmentObject var appearance: AppearanceStore
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @State private var segment = 0
    // 片库/收藏/历史叠加成一摞：当前在最前，左右拉动往后切换，不展开全部
    @State private var libraryIndex = 0
    @State private var favoritesIndex = 0
    @State private var historyIndex = 0
    @State private var mineDragX: CGFloat = 0
    // 叠摞点击散开展开全部，收起回叠摞
    @State private var libraryExpanded = false
    @State private var favoritesExpanded = false
    @State private var historyExpanded = false
    @State private var playEntry: LibraryEntry?
    @State private var libraryKeyword = ""
    @State private var libraryFilter = 0
    @AppStorage("cattv.favorites.style") private var favoritesStyle = "poster"

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    Text("片库").tag(0)
                    Text("收藏").tag(1)
                    Text("历史播放").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(14)
                if segment == 0 {
                    libraryList
                } else if segment == 1 {
                    favoritesList
                } else {
                    historyList
                }
            }
            .background(GlassBackground())
            .background(
                Group {
                    if let entry = playEntry {
                        NavigationLink(
                            destination: playDestination(entry),
                            isActive: Binding(
                                get: { playEntry != nil },
                                set: { if !$0 { playEntry = nil } })
                        ) { EmptyView() }
                        .hidden()
                    }
                }
            )
            .onChange(of: segment) { _ in mineDragX = 0 }
            .navigationTitle("片库")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if segment == 2 && !history.records.isEmpty {
                        Button("清空") { history.clear() }.foregroundColor(Theme.secondary)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 片库（收藏 + 历史合并，同一部只留一条）

    private struct LibraryEntry: Identifiable {
        var id: String
        var name: String
        var pic: String
        var subtitle: String
        var badge: String
        var date: Date
        var fav: FavoriteItem?
        var record: WatchRecord?
    }

    private var libraryEntries: [LibraryEntry] {
        var map: [String: LibraryEntry] = [:]
        var order: [String] = []
        for fav in favorites.items {
            let key = HistoryStore.titleKey(fav.name)
            if map[key] == nil { order.append(key) }
            map[key] = LibraryEntry(
                id: key, name: fav.name, pic: fav.pic,
                subtitle: [fav.year, fav.typeName].filter { !$0.isEmpty }.joined(separator: " · "),
                badge: "收藏", date: fav.addedAt, fav: fav, record: nil)
        }
        for record in history.records {
            let key = HistoryStore.titleKey(record.name)
            if var entry = map[key] {
                entry.record = record
                entry.badge = "收藏 · 历史"
                if entry.pic.isEmpty { entry.pic = record.pic }
                if record.updatedAt > entry.date { entry.date = record.updatedAt }
                if !record.episodeName.isEmpty {
                    entry.subtitle = [entry.subtitle, record.episodeName]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                }
                map[key] = entry
            } else {
                order.append(key)
                map[key] = LibraryEntry(
                    id: key, name: record.name, pic: record.pic,
                    subtitle: record.episodeName,
                    badge: "历史", date: record.updatedAt, fav: nil, record: record)
            }
        }
        return order.compactMap { map[$0] }.sorted { $0.date > $1.date }
    }

    private var filteredLibrary: [LibraryEntry] {
        libraryEntries.filter { entry in
            let filterOK = libraryFilter == 0
                || (libraryFilter == 1 && entry.fav != nil)
                || (libraryFilter == 2 && entry.record != nil)
            let keywordOK = libraryKeyword.isEmpty
                || entry.name.localizedCaseInsensitiveContains(libraryKeyword)
            return filterOK && keywordOK
        }
    }

    @ViewBuilder
    private var libraryList: some View {
        if libraryEntries.isEmpty {
            VStack(spacing: 12) {
                AppIconLogo(size: 72)
                Text("片库还是空的").foregroundColor(Theme.secondary)
                Text("收藏或看过的影片会自动收进片库")
                    .font(.footnote).foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(Theme.secondary).font(.caption)
                        TextField("搜索片库", text: $libraryKeyword)
                            .foregroundColor(Theme.text)
                            .autocapitalization(.none).disableAutocorrection(true)
                        if !libraryKeyword.isEmpty {
                            Button { libraryKeyword = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(Theme.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .liquidGlass(cornerRadius: 14)
                    HStack(spacing: 8) {
                        ForEach(Array(["全部", "收藏", "历史"].enumerated()), id: \.offset) { index, name in
                            Button { libraryFilter = index } label: {
                                Text(name).font(.subheadline)
                                    .foregroundColor(libraryFilter == index ? .black : Theme.text)
                                    .padding(.horizontal, 16).padding(.vertical, 7)
                                    .background(libraryFilter == index ? Theme.accent : Theme.card)
                                    .cornerRadius(16)
                            }.buttonStyle(.plain)
                        }
                        Spacer()
                        Text("共 \(libraryEntries.count) 部 · 收藏 \(favorites.items.count) · 历史 \(history.records.count)")
                            .font(.caption).foregroundColor(Theme.secondary)
                    }
                    if filteredLibrary.isEmpty {
                        Text("没有找到").foregroundColor(Theme.secondary)
                            .frame(maxWidth: .infinity).padding(.top, 30)
                    } else if libraryExpanded {
                        expandedEntries(title: "片库", entries: filteredLibrary) {
                            libraryExpanded = false
                        }
                    } else {
                        stackedEntries(title: "片库", entries: filteredLibrary,
                                       index: $libraryIndex,
                                       cardWidth: Theme.stackedPosterWidth,
                                       cardHeight: Theme.stackedPosterWidth * 1.5 + 36,
                                       onExpand: { libraryExpanded = true }) { entry in
                            libraryCard(entry, width: Theme.stackedPosterWidth)
                        }
                    }
                }
                .padding(16).padding(.bottom, 150)
            }
            .onChange(of: libraryKeyword) { _ in libraryIndex = 0; mineDragX = 0 }
            .onChange(of: libraryFilter) { _ in libraryIndex = 0; mineDragX = 0 }
        }
    }

    /// 叠摞当前卡：统一海报大小 + 收藏/历史徽标 + 历史进度条
    private func libraryCard(_ entry: LibraryEntry,
                             width: CGFloat = Theme.posterCellWidth) -> some View {
        VodCell(item: VodItem(
            id: entry.fav?.vodID ?? entry.record?.vodID ?? entry.id,
            name: entry.name, pic: entry.pic, remarks: "", year: "", area: "",
            actor: "", director: "", content: "",
            typeName: [entry.subtitle, watchDateText(entry.date)]
                .filter { !$0.isEmpty }.joined(separator: " · "),
            playFrom: "", playURL: ""))
            .frame(width: width)
            .overlay(alignment: .topTrailing) {
                Text(entry.badge).font(.caption2.bold()).foregroundColor(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Theme.accent.opacity(0.92)).cornerRadius(8)
                    .padding(6)
            }
            .overlay(alignment: .bottom) {
                if let record = entry.record, record.duration > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.25))
                            Rectangle().fill(Theme.accent)
                                .frame(width: geo.size.width *
                                       min(max(record.position / record.duration, 0), 1))
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 52)
                }
            }
    }

    private var favoriteEntries: [LibraryEntry] {
        favorites.items.map { fav in
            LibraryEntry(
                id: fav.id, name: fav.name, pic: fav.pic,
                subtitle: [fav.year, fav.typeName].filter { !$0.isEmpty }.joined(separator: " · "),
                badge: "收藏", date: fav.addedAt, fav: fav, record: nil)
        }
    }

    private var historyEntries: [LibraryEntry] {
        history.records.map { record in
            LibraryEntry(
                id: record.id, name: record.name, pic: record.pic,
                subtitle: record.episodeName,
                badge: "历史", date: record.updatedAt, fav: nil, record: record)
        }
    }

    private func playDestination(_ entry: LibraryEntry) -> ResolvedPlayView {
        if let fav = entry.fav {
            return ResolvedPlayView(
                item: VodItem(id: fav.vodID, name: fav.name, pic: fav.pic,
                              remarks: fav.remarks, year: fav.year, area: "",
                              actor: "", director: "", content: "",
                              typeName: fav.typeName, playFrom: "", playURL: ""),
                fallbackSource: fav.sourceURL.isEmpty ? nil
                    : MediaSource(name: fav.sourceName, url: fav.sourceURL, type: .cms),
                initialEpisodeURL: entry.record?.episodeURL,
                initialEpisodeName: entry.record?.episodeName ?? "")
        }
        let record = entry.record
        return ResolvedPlayView(
            item: VodItem(id: record?.vodID ?? entry.id, name: entry.name, pic: entry.pic,
                          remarks: record?.remarks ?? "", year: "", area: "",
                          actor: "", director: "", content: "",
                          typeName: record?.episodeName ?? "", playFrom: "", playURL: ""),
            fallbackSource: (record?.sourceURL.isEmpty ?? true) ? nil
                : MediaSource(name: record?.sourceName ?? "", url: record?.sourceURL ?? "", type: .cms),
            initialEpisodeURL: record?.episodeURL,
            initialEpisodeName: record?.episodeName ?? "")
    }

    /// 片库叠加成一摞（跟继续观看一样）：当前在最前、后面的露边叠在后面；
    /// 不是展开全部，左右拉动当前卡片往后切换，点当前播放
    private func stackedEntries<Content: View>(
        title: String, entries: [LibraryEntry], index: Binding<Int>,
        cardWidth: CGFloat, cardHeight: CGFloat,
        onExpand: (() -> Void)? = nil,
        @ViewBuilder card: @escaping (LibraryEntry) -> Content
    ) -> some View {
        let current = entries.isEmpty ? 0 : min(max(index.wrappedValue, 0), entries.count - 1)
        let ordered: [LibraryEntry] = entries.isEmpty ? []
            : Array(entries[current...]) + Array(entries[..<current])
        let visible = Array(ordered.prefix(4))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title3.bold()).foregroundColor(Theme.text)
                Text("\(entries.count) 部").font(.caption).foregroundColor(Theme.secondary)
                Spacer()
                if entries.count > 1 {
                    Text(onExpand != nil ? "左右拉动 · 点击散开" : "左右拉动 · 点当前播放")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
            }
            ZStack(alignment: .topLeading) {
                ForEach(Array(visible.enumerated().reversed()), id: \.element.id) { depth, entry in
                    card(entry)
                        .frame(width: cardWidth, height: cardHeight, alignment: .top)
                        .scaleEffect(1 - CGFloat(depth) * 0.025, anchor: .topLeading)
                        .rotationEffect(.degrees(depth == 0
                            ? Double(mineDragX / 28)
                            : Double(depth) * 2.2),
                            anchor: .bottomLeading)
                        .offset(x: depth == 0 ? mineDragX : CGFloat(depth) * 26,
                                y: CGFloat(depth) * 7)
                        .opacity(depth >= 3 ? 0.55 : 1)
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 5)
                        .zIndex(Double(visible.count - depth))
                        .allowsHitTesting(depth == 0)
                }
                // 片库/收藏/历史（含票根）叠摞卡不显示删除×；
                // 删除走点击散开后长按海报/票根的删除菜单
            }
            .frame(width: cardWidth + 78, height: cardHeight + 21, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .onTapGesture {
                guard abs(mineDragX) < 8 else { return }
                if let onExpand = onExpand {
                    // 点击散开展开全部
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                        onExpand()
                    }
                } else if let entry = ordered.first {
                    playEntry = entry
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { value in
                        if abs(value.translation.width) > abs(value.translation.height) {
                            mineDragX = value.translation.width
                        }
                    }
                    .onEnded { value in
                        let dx = value.translation.width
                        let predicted = value.predictedEndTranslation.width
                        let count = entries.count
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            mineDragX = 0
                            guard count > 1 else { return }
                            if dx < -55 || predicted < -110 {
                                // 当前往后拉到一摞后面，下一部到最前
                                index.wrappedValue = (current + 1) % count
                            } else if dx > 55 || predicted > 110 {
                                index.wrappedValue = (current - 1 + count) % count
                            }
                        }
                    }
            )
            if let entry = ordered.first {
                VStack(spacing: 4) {
                    if entries.count > 1 {
                        Text("\(current + 1) / \(entries.count)")
                            .font(.caption).foregroundColor(Theme.secondary)
                    }
                    Text("\(entry.badge) · \(watchDateText(entry.date))")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: entries.count) { count in
            if index.wrappedValue >= count { index.wrappedValue = max(0, count - 1) }
            mineDragX = 0
        }
    }

    /// 散开展开：全部海报网格（液态玻璃卡），点海报播放，收起回叠摞
    private func expandedEntries(title: String, entries: [LibraryEntry],
                                 onCollapse: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(title) · \(entries.count) 部")
                    .font(.headline).foregroundColor(Theme.text)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                        onCollapse()
                    }
                } label: {
                    Label("收起", systemImage: "chevron.up")
                        .font(.subheadline).foregroundColor(Theme.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .liquidGlass(cornerRadius: 18)
                }
                .buttonStyle(.plain)
            }
            LazyVGrid(columns: Theme.posterGrid, spacing: 18) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
                    NavigationLink(destination: playDestination(entry)) {
                        libraryCard(entry)
                    }
                    .buttonStyle(.plain)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                    .animation(.spring(response: 0.5, dampingFraction: 0.8)
                        .delay(Double(min(offset, 12)) * 0.03), value: entries.count)
                    .contextMenu {
                        Button(role: .destructive) {
                            if let fav = entry.fav { favorites.remove(fav) }
                            if let record = entry.record { history.remove(record) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    /// 收藏票根样式：横版电影票，齿孔虚线 + 票根条码区
    private func favoriteTicket(_ fav: FavoriteItem) -> some View {
        HStack(spacing: 0) {
            PosterImage(urlString: fav.pic)
                .frame(width: 86, height: 122)
                .clipped()
            VStack(alignment: .leading, spacing: 6) {
                Text(fav.name).font(.headline).foregroundColor(Theme.text)
                    .lineLimit(2)
                Text([fav.year, fav.typeName, fav.remarks]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                Spacer()
                Label("收藏于 \(watchDateText(fav.addedAt))", systemImage: "heart.fill")
                    .font(.caption2).foregroundColor(Theme.accent)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            // 齿孔虚线
            VStack(spacing: 5) {
                ForEach(0..<9, id: \.self) { _ in
                    Circle().fill(Theme.bg).frame(width: 5, height: 5)
                }
            }
            .padding(.vertical, 8)
            // 票根
            VStack(spacing: 8) {
                Text("CatTV").font(.caption.bold()).foregroundColor(Theme.accent)
                    .rotationEffect(.degrees(90)).fixedSize()
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array([3, 1, 2, 1, 4, 1, 2, 3, 1, 2].enumerated()), id: \.offset) { _, w in
                        Rectangle().fill(Theme.text.opacity(0.75))
                            .frame(width: CGFloat(w), height: 30)
                    }
                }
                Text("收藏票").font(.caption2).foregroundColor(Theme.secondary)
            }
            .frame(width: 76)
            .padding(.vertical, 10)
        }
        .frame(height: 122)
        .liquidGlass(cornerRadius: 16)
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var favoritesList: some View {
        if favorites.items.isEmpty {
            VStack(spacing: 12) {
                AppIconLogo(size: 72)
                Text("还没有收藏").foregroundColor(Theme.secondary)
                Text("在播放页点「收藏」，影片会出现在这里")
                    .font(.footnote).foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // 收藏叠加成一摞往后拉，不展开全部；票根样式叠当前一张
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Spacer()
                        Picker("", selection: $favoritesStyle) {
                            Text("海报").tag("poster")
                            Text("票根").tag("ticket")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 150)
                    }
                    if favoritesExpanded && favoritesStyle != "ticket" {
                        expandedEntries(title: "收藏", entries: favoriteEntries) {
                            favoritesExpanded = false
                        }
                    } else if favoritesExpanded {
                        HStack {
                            Text("收藏 · \(favorites.items.count) 部")
                                .font(.headline).foregroundColor(Theme.text)
                            Spacer()
                            Button {
                                withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                                    favoritesExpanded = false
                                }
                            } label: {
                                Label("收起", systemImage: "chevron.up")
                                    .font(.subheadline).foregroundColor(Theme.secondary)
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .liquidGlass(cornerRadius: 18)
                            }
                            .buttonStyle(.plain)
                        }
                        LazyVStack(spacing: 14) {
                            ForEach(favorites.items) { fav in
                                NavigationLink(destination: playDestination(
                                    LibraryEntry(id: fav.id, name: fav.name, pic: fav.pic,
                                                 subtitle: "", badge: "收藏",
                                                 date: fav.addedAt, fav: fav, record: nil))) {
                                    favoriteTicket(fav)
                                }
                                .buttonStyle(.plain)
                                .transition(.scale(scale: 0.7).combined(with: .opacity))
                                .contextMenu {
                                    Button(role: .destructive) { favorites.remove(fav) } label: {
                                        Label("取消收藏", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    } else if favoritesStyle == "ticket" {
                        stackedEntries(title: "收藏", entries: favoriteEntries,
                                       index: $favoritesIndex,
                                       cardWidth: min(460, UIScreen.main.bounds.width - 110),
                                       cardHeight: 122,
                                       onExpand: { favoritesExpanded = true }) { entry in
                            if let fav = entry.fav {
                                favoriteTicket(fav)
                            } else {
                                libraryCard(entry)
                            }
                        }
                    } else {
                        stackedEntries(title: "收藏", entries: favoriteEntries,
                                       index: $favoritesIndex,
                                       cardWidth: Theme.stackedPosterWidth,
                                       cardHeight: Theme.stackedPosterWidth * 1.5 + 36,
                                       onExpand: { favoritesExpanded = true }) { entry in
                            libraryCard(entry, width: Theme.stackedPosterWidth)
                        }
                    }
                }
                .padding(16).padding(.bottom, 150)
            }
        }
    }


    /// 观看日期：今天/昨天带时间，更早显示具体日期
    private func watchDateText(_ date: Date) -> String {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            fmt.dateFormat = "今天 HH:mm"
        } else if cal.isDateInYesterday(date) {
            fmt.dateFormat = "昨天 HH:mm"
        } else if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            fmt.dateFormat = "M月d日 HH:mm"
        } else {
            fmt.dateFormat = "yyyy年M月d日"
        }
        return fmt.string(from: date)
    }

    @ViewBuilder
    private var historyList: some View {
        if history.records.isEmpty {
            VStack(spacing: 12) {
                AppIconLogo(size: 72)
                Text("还没有观看记录").foregroundColor(Theme.secondary)
                Text("播放过的影片会出现在这里，首页也能继续观看")
                    .font(.footnote).foregroundColor(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // 历史叠加成一摞往后拉，不展开全部；显示观看日期
            ScrollView {
                Group {
                    if historyExpanded {
                        expandedEntries(title: "历史播放", entries: historyEntries) {
                            historyExpanded = false
                        }
                    } else {
                        stackedEntries(title: "历史播放", entries: historyEntries,
                                       index: $historyIndex,
                                       cardWidth: Theme.stackedPosterWidth,
                                       cardHeight: Theme.stackedPosterWidth * 1.5 + 36,
                                       onExpand: { historyExpanded = true }) { entry in
                            libraryCard(entry, width: Theme.stackedPosterWidth)
                        }
                    }
                }
                .padding(16).padding(.bottom, 150)
            }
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

// MARK: - 继续观看换源解析（按片名在当前源重搜，找不到去其他启用源）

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
                    AppIconLogo(size: 64)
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
    @EnvironmentObject var appearance: AppearanceStore
    @EnvironmentObject var store: SourceStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @State private var channels: [LiveChannel] = []
    @State private var keyword = ""
    @State private var loading = false
    @State private var errorText: String?
    @State private var selectedGroup: String? = nil
    @State private var selectedChannel: LiveChannel?
    @State private var liveLineIndex = 0
    @State private var showLiveSourcePicker = false
    @State private var liveFullscreen = false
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
                                Text(ch.name).font(.title3.bold()).foregroundColor(Theme.text)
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
                        Button {
                            showLiveSourcePicker = true
                        } label: {
                            Label(source?.name ?? "选源", systemImage: "antenna.radiowaves.left.and.right")
                                .foregroundColor(Theme.secondary)
                        }
                    }
                }
            }
            .sheet(isPresented: $showLiveSourcePicker) {
                liveSourcePicker
            }
            .fullScreenCover(isPresented: $liveFullscreen) {
                ZStack {
                    Color.black.ignoresSafeArea()
                    liveSurface(isFullscreen: true)
                }
                .preferredColorScheme(.dark)
            }
        }
        .navigationViewStyle(.stack)
        .task {
            if channels.isEmpty { await reload() }
        }
        .onDisappear { controller.stop() }
    }

    /// 直播源选取：整行可点，当前源打勾，同名源显示域名区分
    private var liveSourcePicker: some View {
        NavigationView {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(store.liveSources) { s in
                        let isCurrent = s.id == source?.id
                        Button {
                            selectLiveSource(s)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .foregroundColor(isCurrent ? Theme.accent : Theme.secondary)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name.isEmpty ? "未命名直播源" : s.name)
                                        .foregroundColor(Theme.text).lineLimit(1)
                                    Text(URL(string: s.url)?.host ?? s.url)
                                        .font(.caption2).foregroundColor(Theme.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if isCurrent {
                                    Text("当前").font(.caption.bold())
                                        .foregroundColor(Theme.accent)
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(Theme.accent)
                                }
                            }
                            .padding(.horizontal, 14).padding(.vertical, 12)
                            .background(isCurrent ? Theme.accent.opacity(0.14) : Theme.card)
                            .cornerRadius(14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(GlassBackground())
            .navigationTitle("选取直播源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showLiveSourcePicker = false }
                        .foregroundColor(Theme.accent)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func selectLiveSource(_ s: MediaSource) {
        showLiveSourcePicker = false
        guard s.id != source?.id else { return }
        store.selectLive(s)
        selectedChannel = nil
        selectedGroup = nil
        keyword = ""
        channels = []
        controller.stop()
        Task { await reload(source: s) }
    }

    private var playerArea: some View {
        Group {
            if selectedChannel == nil {
                ZStack {
                    Color.black
                    VStack(spacing: 10) {
                        Image(systemName: "tv").font(.largeTitle).foregroundColor(.white.opacity(0.7))
                        Text("点频道开始播放").foregroundColor(.white.opacity(0.8))
                        if let source = source {
                            Text("当前直播源：\(source.name)")
                                .font(.caption).foregroundColor(.white.opacity(0.55))
                        }
                    }
                }
            } else if liveFullscreen {
                // 全屏时内嵌处只留黑占位，同一播放器不被两处同时挂载
                Color.black
            } else {
                liveSurface(isFullscreen: false)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .cornerRadius(14)
        .clipped()
    }

    private func liveSurface(isFullscreen: Bool) -> some View {
        PlayerSurface(
            controller: controller,
            title: selectedChannel?.name ?? "直播",
            onBack: isFullscreen ? { liveFullscreen = false } : nil,
            onFullscreen: { liveFullscreen.toggle() },
            isFullscreen: isFullscreen)
    }

    private var channelPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary).font(.caption)
                TextField("搜索频道", text: $keyword)
                    .foregroundColor(Theme.text).autocapitalization(.none).disableAutocorrection(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .liquidGlass(cornerRadius: 12)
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

    private func reload(source overrideSource: MediaSource? = nil) async {
        guard let source = overrideSource ?? source else { return }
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
    @AppStorage("cattv.appearance.gridMin3") private var gridMin = 104.0
    @AppStorage("cattv.appearance.posterEntrance") private var posterEntrance = "gravity"
    @AppStorage("cattv.player.accent") private var playerAccent = "follow"
    @AppStorage("cattv.danmaku.defaultOn") private var danmakuDefaultOn = true
    @AppStorage("cattv.danmaku.fontSize") private var danmakuFontSize = 15.0
    @AppStorage("cattv.danmaku.opacity") private var danmakuOpacity = 1.0
    @AppStorage("cattv.danmaku.area") private var danmakuArea = 0.5
    @AppStorage("cattv.danmaku.speed") private var danmakuSpeed = 8.0
    @AppStorage("cattv.danmaku.colorMode") private var danmakuColorMode = "original"
    @AppStorage("cattv.danmaku.blockWords") private var danmakuBlockWords = ""
    @AppStorage("cattv.playback.autoNext") private var autoNext = true
    @AppStorage("cattv.playback.removeAds") private var removeAds = true
    @AppStorage("cattv.splash.text") private var splashText = "CatTV"
    @AppStorage("cattv.splash.style") private var splashStyle = "icon"
    @State private var currentIconName: String? = CurrentAppIcon.savedName
    @State private var iconMessage: String?
    @State private var checkingUpdate = false
    @State private var updateMessage: String?
    @State private var updateURL: URL?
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
            .liquidGlass(cornerRadius: 14)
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
            Text("设置").font(.largeTitle.bold()).foregroundColor(Theme.text)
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
                        Picker("", selection: $appearanceMode) {
                            Text("深色").tag("dark")
                            Text("浅色").tag("light")
                            Text("跟随系统").tag("system")
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 300)
                        .onChange(of: appearanceMode) { _ in appearance.bump() }
                    }
                    HStack {
                        Text("海报大小").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { gridMin },
                            set: { gridMin = $0; appearance.bump() })) {
                            Text("紧凑").tag(88.0)
                            Text("标准").tag(104.0)
                            Text("大图").tag(124.0)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 300)
                    }
                    HStack {
                        Text("海报入场动画").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { posterEntrance },
                            set: { posterEntrance = $0; PosterEntranceStore.reset(); appearance.bump() })) {
                            Text("重力掉落").tag("gravity")
                            Text("黑洞散开").tag("blackhole")
                            Text("方块堆叠").tag("blocks")
                            Text("关闭").tag("off")
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 420)
                    }
                    Divider().background(Theme.text.opacity(0.1))
                    Text("应用图标（点图片更换，桌面图标跟着变）").foregroundColor(Theme.text)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(Array([("蓝猫", nil as String?, "IconThumbBlueCat"),
                                           ("青蛙", "AppIconFrog", "IconThumbFrog"),
                                           ("蓝马", "AppIconHorse", "IconThumbHorse"),
                                           ("橘猫", "AppIconOrange", "IconThumbOrange"),
                                           ("羊驼", "AppIconAlpaca", "IconThumbAlpaca"),
                                           ("奶牛", "AppIconCow", "IconThumbCow")].enumerated()),
                                    id: \.offset) { _, item in
                                let selected = currentIconName == item.1
                                Button {
                                    guard UIApplication.shared.supportsAlternateIcons else {
                                        iconMessage = "当前签名不支持更换图标"
                                        return
                                    }
                                    UIApplication.shared.setAlternateIconName(item.1) { error in
                                        DispatchQueue.main.async {
                                            if let error = error {
                                                iconMessage = "更换失败：\(error.localizedDescription)"
                                            } else {
                                                currentIconName = item.1
                                                CurrentAppIcon.save(item.1)
                                                iconMessage = "已更换为\(item.0)图标，开机画面和加载占位图也跟着换了"
                                                NotificationCenter.default.post(
                                                    name: Notification.Name("cattv.iconChanged"),
                                                    object: nil)
                                            }
                                        }
                                    }
                                } label: {
                                    VStack(spacing: 6) {
                                        Group {
                                            if let thumb = UIImage(named: item.2)
                                                ?? item.1.flatMap({ UIImage(named: $0) }) {
                                                Image(uiImage: thumb).resizable().scaledToFill()
                                            } else {
                                                Theme.cardLight
                                            }
                                        }
                                        .frame(width: 64, height: 64)
                                        .clipped().cornerRadius(14)
                                        .overlay(RoundedRectangle(cornerRadius: 14)
                                            .stroke(selected ? Theme.accent : Color.white.opacity(0.18),
                                                    lineWidth: selected ? 3 : 1))
                                        .overlay(alignment: .topTrailing) {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 20))
                                                    .foregroundColor(Theme.accent)
                                                    .background(Circle().fill(Color.black.opacity(0.35)))
                                                    .offset(x: 6, y: -6)
                                            }
                                        }
                                        Text(item.0).font(.caption)
                                            .foregroundColor(selected ? Theme.accent : Theme.secondary)
                                    }
                                    .frame(minWidth: 72, minHeight: 92)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("更换为\(item.0)图标")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    if let iconMessage = iconMessage {
                        Text(iconMessage).font(.caption).foregroundColor(Theme.secondary)
                    }
                    Text("开机画面（图标就是上面更换的应用图标）").foregroundColor(Theme.text)
                    TextField("开机文字（例如：CatTV 陪你看剧）", text: $splashText)
                        .foregroundColor(Theme.text)
                        .padding(10).background(.thinMaterial).cornerRadius(9)
                    Picker("开机样式", selection: $splashStyle) {
                        Text("应用图标大图").tag("icon")
                        Text("简洁文字").tag("text")
                        Text("关闭").tag("off")
                    }.pickerStyle(.segmented)
                        .onAppear { if splashStyle == "cow" { splashStyle = "icon" } }
                }
    }


    private var playbackSection: some View {
                card(title: "播放", note: nil) {
                    Toggle("弹幕默认开启", isOn: $danmakuDefaultOn).foregroundColor(Theme.text)
                    HStack {
                        Text("弹幕字号").foregroundColor(Theme.text)
                        Slider(value: $danmakuFontSize, in: 11...24, step: 1)
                        Text("\(Int(danmakuFontSize))").foregroundColor(Theme.secondary).frame(width: 28)
                    }
                    HStack {
                        Text("弹幕透明度").foregroundColor(Theme.text)
                        Slider(value: $danmakuOpacity, in: 0.2...1, step: 0.05)
                        Text("\(Int(danmakuOpacity * 100))%").foregroundColor(Theme.secondary).frame(width: 42)
                    }
                    HStack {
                        Text("弹幕区域").foregroundColor(Theme.text)
                        Slider(value: $danmakuArea, in: 0.2...1, step: 0.1)
                        Text(danmakuArea >= 0.95 ? "全屏" : "\(Int(danmakuArea * 100))%").foregroundColor(Theme.secondary).frame(width: 42)
                    }
                    HStack {
                        Text("弹幕速度").foregroundColor(Theme.text)
                        Slider(value: $danmakuSpeed, in: 5...14, step: 1)
                        Text(danmakuSpeed <= 6 ? "快" : (danmakuSpeed >= 12 ? "慢" : "中")).foregroundColor(Theme.secondary).frame(width: 28)
                    }
                    HStack {
                        Text("弹幕颜色").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: $danmakuColorMode) {
                            Text("原色").tag("original")
                            Text("全彩").tag("colorful")
                            Text("纯白").tag("white")
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                    }
                    TextField("弹幕屏蔽词（逗号分隔，如：剧透,广告）", text: $danmakuBlockWords)
                        .foregroundColor(Theme.text)
                        .padding(10).background(.thinMaterial).cornerRadius(9)
                    Toggle("自动连播下一集（预留）", isOn: $autoNext).foregroundColor(Theme.text)
                    Toggle("去除 m3u8 广告", isOn: $removeAds).foregroundColor(Theme.text)
                    Text("播放前过滤 m3u8 里插入的广告切片（点播生效，直播不处理）；过滤失败会自动播原地址。")
                        .font(.caption).foregroundColor(Theme.secondary)
                    HStack {
                        Text("播放器主题色").foregroundColor(Theme.text)
                        Spacer()
                        Picker("", selection: $playerAccent) {
                            Text("跟随主题").tag("follow")
                            Text("竹绿").tag("green")
                            Text("粉色").tag("pink")
                            Text("蓝色").tag("blue")
                            Text("紫色").tag("purple")
                            Text("橙色").tag("orange")
                            Text("红色").tag("red")
                        }
                        .pickerStyle(.menu)
                        .accentColor(Theme.playerAccent)
                    }
                    Text("一指倍速：长按画面加速，横滑换挡（1.25x–3x），上滑锁定倍速，点按画面恢复。双击左右快退/快进 10 秒。直播和点播都支持小窗（画中画）与全屏。")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
    }


    private var aboutSection: some View {
                card(title: "关于", note: nil) {
                    HStack(spacing: 12) {
                        AppIconLogo(size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("CatTV").font(.headline).foregroundColor(Theme.text)
                            Text("开发者：FeiXiaofei").font(.caption).foregroundColor(Theme.secondary)
                        }
                        Spacer()
                        Text(currentVersionText).foregroundColor(Theme.secondary)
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
                    Button {
                        Task { await checkForUpdate() }
                    } label: {
                        HStack(spacing: 8) {
                            if checkingUpdate {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(checkingUpdate ? "正在检查更新…" : "检查版本更新")
                            Spacer()
                            Text("当前 \(currentVersionText)").font(.caption)
                        }
                        .foregroundColor(Theme.accent)
                        .padding(12).liquidGlass(cornerRadius: 10)
                    }
                    .buttonStyle(.plain)
                    .disabled(checkingUpdate)
                    if let updateMessage = updateMessage {
                        Text(updateMessage).font(.caption).foregroundColor(Theme.secondary)
                    }
                    if let updateURL = updateURL {
                        Link(destination: updateURL) {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.down.circle.fill")
                                Text("下载新版 IPA（未签名，需自签）")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }
                            .foregroundColor(Theme.accent)
                            .padding(12).background(.thinMaterial).cornerRadius(10)
                        }
                    }
                    Text("CatTV iOS 版不内置任何片源，所有内容来自你自己添加的源。请只添加你有权使用的源。")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
    }

    private var currentVersionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4.3.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    private func checkForUpdate() async {
        checkingUpdate = true
        updateMessage = nil
        updateURL = nil
        defer { checkingUpdate = false }
        do {
            if let update = try await AppUpdateChecker.fetchLatestUpdate() {
                updateMessage = "发现新版本 v\(update.remoteVersion)（当前 v\(update.localVersion)），点下面下载。"
                updateURL = update.downloadURL
            } else {
                updateMessage = "已是最新版本 v\(AppUpdateChecker.localVersion)。"
            }
        } catch {
            updateMessage = "检查失败：\(error.localizedDescription)"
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
                        Text("设定全部源").foregroundColor(Theme.text)
                        Text(store.sourceLocked
                             ? "已开启：全部 \(store.cmsSources.count) 个源都选取使用"
                             : "开启后全部源都选取使用")
                            .font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { store.sourceLocked },
                        set: { locked in
                            store.sourceLocked = locked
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
            .liquidGlass(cornerRadius: 12)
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
                        Text(sub?.name ?? "手动添加").font(.subheadline.bold())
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
                        Text(store.sourceLocked ? "当前·全部源" : "当前")
                            .font(.caption2.bold()).foregroundColor(Theme.accent)
                    }
                    if source.stale {
                        Text("已失效").font(.caption2.bold()).foregroundColor(.orange)
                    }
                    if let ok = testResults[source.id] {
                        Text(ok ? "可用" : "不可用")
                            .font(.caption2.bold())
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
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .liquidGlass(cornerRadius: 14)
        .contentShape(Rectangle())
    }
}

struct EditSourceView: View {
    var source: MediaSource
    @EnvironmentObject var store: SourceStore
    @Environment(\.presentationMode) var presentationMode
    @State private var name: String
    @State private var url: String
    @State private var testing = false
    @State private var testResult: String?
    @State private var showDeleteConfirm = false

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
                Section {
                    Button(testing ? "测试中…" : "测试连接") {
                        testing = true
                        testResult = nil
                        var target = source
                        target.name = name
                        target.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            let ok = await SourceTester.test(target)
                            testResult = ok ? "连接正常，这个源能用。" : "连不上，检查地址或网络（GitHub 配置没开 VPN 时可能加载失败）。"
                            testing = false
                        }
                    }
                    .disabled(testing || url.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let testResult = testResult {
                        Text(testResult).font(.footnote).foregroundColor(.secondary)
                    }
                }
                Section {
                    Button("删除这个源", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
            }
            .confirmationDialog("删除这个源？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.delete(source)
                    presentationMode.wrappedValue.dismiss()
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("删除后这个源不会再出现在列表里。")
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
                Section(header: Text("粘贴配置导入"),
                        footer: Text("复制 TVBox/FongMi JSON 链接、JSON 文本或 M3U 直播链接后，点下面按钮自动识别填入；也可以粘贴并直接导入。")) {
                    Button {
                        pasteFromClipboard(autoImport: false)
                    } label: {
                        Label("从剪贴板粘贴填入", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        pasteFromClipboard(autoImport: true)
                    } label: {
                        Label("粘贴并直接导入", systemImage: "square.and.arrow.down")
                    }
                    .disabled(importing)
                    if let message = message, type != .tvbox {
                        Text(message).font(.footnote).foregroundColor(.secondary)
                    }
                }
                Section(header: Text("源类型")) {
                    Picker("类型", selection: $type) {
                        ForEach(SourceType.allCases.filter { $0 != .cloud }) { t in Text(t.rawValue).tag(t) }
                    }.pickerStyle(.segmented)
                }
                if type == .tvbox {
                    Section(header: Text("TVBox / FongMi JSON 接口"),
                            footer: Text("给配置起个名字，导入的源会按这个名字分组折叠展示，不会全部平铺。支持一行一个 JSON 链接批量导入；开启自动更新后，启动时会自动重新拉取合并，失效站点会标记。也可以直接粘贴 JSON 文本（文本导入不能自动更新）。type=1 苹果CMS 站点可选；lives 导入直播源；danmaku 导入弹幕源；JS/JAR 蜘蛛站（type=3）iOS 不支持，跳过并说明。")) {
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

    /// 粘贴配置导入：自动识别 JSON 文本 / JSON 链接 / M3U 直播链接
    private func pasteFromClipboard(autoImport: Bool) {
        let raw = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else {
            message = "剪贴板是空的，先复制配置链接或 JSON 文本再粘贴。"
            return
        }
        if raw.hasPrefix("{") {
            type = .tvbox
            url = raw
            if configName.trimmingCharacters(in: .whitespaces).isEmpty {
                configName = "粘贴配置"
            }
            message = "已粘贴 JSON 配置文本，点「导入配置」完成导入。"
            if autoImport { Task { await importTVBox() } }
            return
        }
        let lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        guard !lines.isEmpty else {
            message = "剪贴板内容不是 JSON 配置或链接，没有填入。"
            return
        }
        if lines.count == 1, lines[0].lowercased().contains(".m3u") {
            type = .live
            url = lines[0]
            if name.isEmpty { name = "粘贴直播" }
            message = "已粘贴 M3U 直播链接。"
            if autoImport {
                store.add(name: name, url: url, type: .live)
                successMessage = "已添加直播源「\(name)」，已经加进去了。"
            }
            return
        }
        type = .tvbox
        url = lines.joined(separator: "\n")
        if configName.trimmingCharacters(in: .whitespaces).isEmpty {
            configName = "粘贴配置"
        }
        message = "已粘贴 \(lines.count) 个 JSON 配置链接，点「导入配置」完成导入。"
        if autoImport { Task { await importTVBox() } }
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
                lines.append("导入完成：点播 \(result.cmsSites.count) 个、直播 \(result.liveSources.count) 个、弹幕 \(result.danmakuSources.count) 个（新增 \(outcome.added)），跳过 \(result.skipped) 个 JS/JAR 蜘蛛站（type=3，iOS 不支持），已按配置名分组。")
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
                    lines.append("「\(name.isEmpty ? link : name)」导入完成：点播 \(result.cmsSites.count) 个、直播 \(result.liveSources.count) 个、弹幕 \(result.danmakuSources.count) 个（新增 \(outcome.added)，失效 \(outcome.stale)），跳过 \(result.skipped) 个 JS/JAR 蜘蛛站（type=3，iOS 不支持）。")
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
