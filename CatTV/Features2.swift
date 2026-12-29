import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 网盘源浏览（设置单独分类入口）

struct CloudBrowseView: View {
    var source: MediaSource
    @State private var path = "/"
    @State private var files: [CloudFile] = []
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(source.name).font(.headline).foregroundColor(Theme.text)
                Text(cloudKindName(source.note)).font(.caption2).bold()
                    .foregroundColor(Theme.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.16)).cornerRadius(5)
                Spacer()
                if path != "/" {
                    Button("上一级") { goUp() }.font(.caption).foregroundColor(Theme.accent)
                }
                Button("刷新") { Task { await load() } }.font(.caption).foregroundColor(Theme.accent)
            }
            Text(path).font(.caption2).foregroundColor(Theme.secondary).lineLimit(1)
            if source.note == "aliyun" || source.note == "quark" {
                Text(CloudService.shareInfo(source)).font(.caption).foregroundColor(.orange)
            }
            if loading { ProgressView().tint(Theme.accent) }
            if let message = message {
                Text(message).font(.caption).foregroundColor(Theme.secondary)
            }
            ForEach(files) { file in
                if file.isDir {
                    Button {
                        path = file.path
                        Task { await load() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill").foregroundColor(Theme.accent)
                            Text(file.name).foregroundColor(Theme.text).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundColor(Theme.secondary)
                        }
                        .padding(.vertical, 9).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if isVideo(file.name) {
                    NavigationLink(destination: SimplePlayerView(title: file.name, urlString: file.url)) {
                        HStack(spacing: 10) {
                            Image(systemName: "play.circle.fill").foregroundColor(Theme.accent)
                            Text(file.name).foregroundColor(Theme.text).lineLimit(1)
                            Spacer()
                            if file.size > 0 {
                                Text(sizeText(file.size)).font(.caption2).foregroundColor(Theme.secondary)
                            }
                        }
                        .padding(.vertical, 9).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "doc").foregroundColor(Theme.secondary)
                        Text(file.name).foregroundColor(Theme.secondary).lineLimit(1)
                    }
                    .padding(.vertical, 9)
                }
                Divider().background(Theme.text.opacity(0.07))
            }
        }
        .task { await load() }
    }

    private func isVideo(_ name: String) -> Bool {
        let lower = name.lowercased()
        return [".mp4", ".m3u8", ".mov", ".m4v", ".mkv", ".avi", ".flv", ".ts", ".webm"]
            .contains { lower.hasSuffix($0) }
    }
    private func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    private func goUp() {
        var parts = path.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        path = "/" + parts.joined(separator: "/")
        if path.isEmpty { path = "/" }
        Task { await load() }
    }
    private func load() async {
        loading = true
        files = await CloudService.list(source: source, path: path)
        loading = false
        if files.isEmpty && source.note != "aliyun" && source.note != "quark" {
            message = "没读到文件，检查地址/账号（WebDAV 可填 https://用户名:密码@主机/路径）"
        } else {
            message = nil
        }
    }
}

func cloudKindName(_ note: String) -> String {
    switch note {
    case "webdav": return "WebDAV"
    case "alist": return "Alist"
    case "aliyun": return "阿里云盘"
    case "quark": return "夸克网盘"
    default: return "网盘"
    }
}

// MARK: - 本地文件 / 下载

struct LocalLibraryView: View {
    @EnvironmentObject var library: LocalLibrary
    @State private var showingImporter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地视频 / 下载缓存").font(.headline).foregroundColor(Theme.text)
                Spacer()
                Button {
                    showingImporter = true
                } label: {
                    Label("导入文件", systemImage: "square.and.arrow.down")
                        .font(.caption).foregroundColor(Theme.accent)
                }
                .buttonStyle(.plain)
            }
            Text("导入的视频和下载缓存都在这里，点开直接播放。m3u8 下载的是清单缓存，分片仍需网络；mp4 是完整离线文件。")
                .font(.caption).foregroundColor(Theme.secondary)
            ForEach(Array(library.downloading.sorted(by: { $0.key < $1.key })), id: \.key) { url, fraction in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle").foregroundColor(Theme.accent)
                        Text("下载中…").foregroundColor(Theme.text).font(.subheadline)
                        Spacer()
                        Text("\(Int(fraction * 100))%").font(.caption).monospacedDigit()
                            .foregroundColor(Theme.accent)
                    }
                    ProgressView(value: min(max(fraction, 0), 1))
                        .progressViewStyle(.linear).tint(Theme.accent)
                    Text(url).font(.caption2).foregroundColor(Theme.secondary).lineLimit(1)
                }
                .padding(.vertical, 8)
                Divider().background(Theme.text.opacity(0.07))
            }
            if library.items.isEmpty && library.downloading.isEmpty {
                Text("还没有本地文件").foregroundColor(Theme.secondary).font(.subheadline)
            }
            ForEach(library.items) { item in
                HStack(spacing: 10) {
                    NavigationLink(destination: SimplePlayerView(
                        title: item.name,
                        urlString: library.url(for: item).absoluteString)) {
                        HStack(spacing: 10) {
                            Image(systemName: item.isDownload ? "arrow.down.circle.fill" : "film.fill")
                                .foregroundColor(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).foregroundColor(Theme.text).lineLimit(1)
                                Text(item.isDownload ? "下载缓存" : "本地导入")
                                    .font(.caption2).foregroundColor(Theme.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button {
                        library.delete(item)
                    } label: {
                        Image(systemName: "trash").foregroundColor(.red.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 8)
                Divider().background(Theme.text.opacity(0.07))
            }
        }
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                urls.forEach { library.importFile(from: $0) }
            }
        }
    }
}

// MARK: - 豆瓣榜单

struct DoubanHotView: View {
    var onSearch: (String) -> Void
    @Environment(\.horizontalSizeClass) var sizeClass
    @State private var movies: [DoubanItem] = []
    @State private var tvs: [DoubanItem] = []
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("豆瓣热门").font(.headline).foregroundColor(Theme.text)
                Spacer()
                Button("刷新") { Task { await load() } }.font(.caption).foregroundColor(Theme.accent)
            }
            if loading { ProgressView().tint(Theme.accent) }
            if movies.isEmpty && tvs.isEmpty && !loading {
                Text("豆瓣接口暂时没返回（可能被限流），稍后刷新").font(.caption).foregroundColor(Theme.secondary)
            }
            // 固定高度占位：豆瓣数据回来前后不挤动下面内容
            if movies.isEmpty && tvs.isEmpty {
                Color.clear.frame(height: 8)
            }
            row(title: "热门电影", items: movies)
            row(title: "热门剧集", items: tvs)
            Text("点海报在当前源匹配后直接播放").font(.caption2).foregroundColor(Theme.secondary)
        }
        .task { if movies.isEmpty { await load() } }
    }

    private func row(title: String, items: [DoubanItem]) -> some View {
        // 与主页电影行同款海报墙：大圆角卡片、标题居中、不显示源名
        let columns = sizeClass == .regular ? 10 : 4
        let shown = Array(items.prefix(columns * 2))
        let rows = stride(from: 0, to: shown.count, by: columns).map {
            Array(shown[$0..<min($0 + columns, shown.count)])
        }
        return VStack(alignment: .leading, spacing: 8) {
            if !shown.isEmpty {
                Text(title).font(.subheadline).bold().foregroundColor(Theme.text)
                VStack(spacing: 18) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, rowItems in
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(rowItems) { item in
                                NavigationLink(destination: ResolvedPlayView(
                                    item: VodItem(id: "", name: item.title, pic: item.cover,
                                                  remarks: "", year: "", area: "", actor: "",
                                                  director: "", content: "", typeName: "",
                                                  playFrom: "", playURL: ""),
                                    fallbackSource: nil)) {
                                    VodCell(item: VodItem(id: item.id, name: item.title, pic: item.cover,
                                                          remarks: "", year: "", area: "", actor: "",
                                                          director: "", content: "", typeName: "",
                                                          playFrom: "", playURL: "",
                                                          score: item.rate))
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
    }

    private func load() async {
        loading = true
        async let m = DoubanService.hot(type: "movie")
        async let t = DoubanService.hot(type: "tv")
        movies = await m
        tvs = await t
        loading = false
    }
}
