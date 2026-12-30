import SwiftUI
import UIKit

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
                Text(cloudKindName(source.note)).font(.caption2.bold())
                    .foregroundColor(Theme.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.16)).cornerRadius(5)
                Spacer()
                if path != "/" {
                    Button("上一级") { goUp() }.font(.caption).foregroundColor(Theme.accent)
                }
                Button { Task { await load() } } label: {
                    Text("刷新").font(.caption).foregroundColor(Theme.accent)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .liquidGlass(cornerRadius: 16)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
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

// MARK: - 豆瓣榜单

struct DoubanHotView: View {
    var onSearch: (String) -> Void
    @State private var movies: [DoubanItem] = []
    @State private var tvs: [DoubanItem] = []
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("豆瓣热门").font(.headline).foregroundColor(Theme.text)
                Spacer()
                Button { Task { await load() } } label: {
                    Text("刷新").font(.caption).foregroundColor(Theme.accent)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .liquidGlass(cornerRadius: 16)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if loading { ProgressView().tint(Theme.accent) }
            if movies.isEmpty && tvs.isEmpty && !loading {
                Text("豆瓣接口暂时没返回（可能被限流），稍后刷新").font(.caption).foregroundColor(Theme.secondary)
            }
            // 固定高度占位：豆瓣数据回来前后不挤动下面内容
            if movies.isEmpty && tvs.isEmpty {
                Color.clear.frame(height: 8)
            }
            row(title: "热门剧集", items: tvs)
            row(title: "热门电影", items: movies)
            Text("点海报在当前源匹配后直接播放").font(.caption2).foregroundColor(Theme.secondary)
        }
        .task { if movies.isEmpty { await load() } }
    }

    private func row(title: String, items: [DoubanItem]) -> some View {
        // 与主页电影行同款海报墙：大圆角卡片、标题居中、不显示源名
        let columns = Theme.posterColumns
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.bold()).foregroundColor(Theme.text)
            if !items.isEmpty {
                LazyVGrid(columns: Theme.posterGrid,
                          alignment: .leading, spacing: 18) {
                    ForEach(Array(items.prefix(columns * 2))) { item in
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
