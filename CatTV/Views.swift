import SwiftUI
import AVKit

struct ContentView: View {
    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
            LiveView()
                .tabItem { Label("直播", systemImage: "tv.fill") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}

struct EmptySourceView: View {
    var text: String
    var body: some View {
        VStack(spacing: 12) {
            Text("🐱").font(.system(size: 56))
            Text(text).foregroundColor(.secondary).multilineTextAlignment(.center)
            Text("到「设置」里添加你自己的源").font(.footnote).foregroundColor(.secondary)
        }.padding()
    }
}

// MARK: - 首页（CMS 点播）

struct HomeView: View {
    @EnvironmentObject var store: SourceStore
    @State private var selectedSourceID: UUID?
    @State private var categories: [CMSCategory] = []
    @State private var selectedCategory: String?
    @State private var items: [VodItem] = []
    @State private var page = 1
    @State private var pageCount = 1
    @State private var keyword = ""
    @State private var loading = false
    @State private var errorText: String?

    private var source: MediaSource? {
        store.cmsSources.first { $0.id == selectedSourceID } ?? store.cmsSources.first
    }

    var body: some View {
        NavigationView {
            Group {
                if store.cmsSources.isEmpty {
                    EmptySourceView(text: "还没有点播源")
                } else {
                    content
                }
            }
            .navigationTitle("CatTV")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !store.cmsSources.isEmpty {
                        Menu {
                            ForEach(store.cmsSources) { s in
                                Button(s.name) {
                                    selectedSourceID = s.id
                                    Task { await reload() }
                                }
                            }
                        } label: {
                            Label(source?.name ?? "选源", systemImage: "server.rack")
                        }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task {
            if items.isEmpty { await reload() }
        }
        .onChange(of: store.sources.count) { _ in
            selectedCategory = nil; keyword = ""
            Task { await reload() }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("搜索影片", text: $keyword)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                Button("搜索") { Task { await reload() } }
            }.padding(.horizontal).padding(.top, 8)

            if !categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        categoryChip(name: "全部", id: nil)
                        ForEach(categories) { c in categoryChip(name: c.name, id: c.id) }
                    }.padding(.horizontal).padding(.vertical, 8)
                }
            }

            if loading && items.isEmpty {
                Spacer(); ProgressView("加载中…"); Spacer()
            } else if let errorText = errorText, items.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Text(errorText).foregroundColor(.secondary)
                    Button("重试") { Task { await reload() } }
                }
                Spacer()
            } else {
                ScrollView {
                    HStack {
                        Text(keyword.isEmpty ? (selectedCategory == nil ? "主页推荐" : "分类列表") : "搜索结果")
                            .font(.headline)
                        Spacer()
                        if let source = source {
                            Text(source.name).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                    }.padding(.horizontal).padding(.top, 10)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 14) {
                        ForEach(items) { item in
                            NavigationLink(destination: DetailView(item: item, source: source)) {
                                VodCell(item: item)
                            }.buttonStyle(.plain)
                        }
                    }.padding()
                    if page < pageCount {
                        Button(loading ? "加载中…" : "加载更多") {
                            Task { await loadMore() }
                        }.padding(.bottom, 20)
                    }
                }
            }
        }
    }

    private func categoryChip(name: String, id: String?) -> some View {
        Button(name) {
            selectedCategory = id
            Task { await reload() }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(selectedCategory == id ? Color.orange : Color.gray.opacity(0.18))
        .foregroundColor(selectedCategory == id ? .white : .primary)
        .cornerRadius(14)
    }

    private func reload() async {
        guard let source = source else { return }
        loading = true; errorText = nil; page = 1
        do {
            let result = try await CMSService.fetch(base: source.url, page: 1,
                                                    categoryID: selectedCategory,
                                                    keyword: keyword.isEmpty ? nil : keyword)
            categories = result.categories
            items = result.items
            pageCount = result.pageCount
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
            items = []
        }
        loading = false
    }

    private func loadMore() async {
        guard let source = source, page < pageCount, !loading else { return }
        loading = true
        do {
            let result = try await CMSService.fetch(base: source.url, page: page + 1,
                                                    categoryID: selectedCategory,
                                                    keyword: keyword.isEmpty ? nil : keyword)
            page += 1
            items.append(contentsOf: result.items)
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
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: URL(string: item.pic)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.gray.opacity(0.2).overlay(Text("🐱"))
                }
                .frame(height: 145)
                .clipped()
                .cornerRadius(8)
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption2).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.6)).cornerRadius(4)
                        .padding(4)
                }
            }
            Text(item.name).font(.subheadline).lineLimit(1).foregroundColor(.primary)
            Text([item.year, item.typeName].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundColor(.secondary).lineLimit(1)
        }
    }
}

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
                HStack(alignment: .top, spacing: 12) {
                    AsyncImage(url: URL(string: shown.pic)) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.gray.opacity(0.2).overlay(Text("🐱"))
                    }
                    .frame(width: 110, height: 155).clipped().cornerRadius(8)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(shown.name).font(.title3).bold()
                        if !shown.remarks.isEmpty { Text(shown.remarks).foregroundColor(.orange) }
                        infoLine("年份", shown.year)
                        infoLine("地区", shown.area)
                        infoLine("类型", shown.typeName)
                        infoLine("导演", shown.director)
                        infoLine("演员", shown.actor)
                    }
                }
                if !shown.content.isEmpty {
                    Text("简介").font(.headline)
                    Text(shown.content).font(.subheadline).foregroundColor(.secondary)
                }
                if loading {
                    ProgressView("加载播放地址…")
                } else if groups.isEmpty {
                    Text("这个源没有返回可播放地址").foregroundColor(.secondary)
                } else {
                    ForEach(groups) { group in
                        Text(group.name).font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10)], spacing: 10) {
                            ForEach(group.episodes) { ep in
                                NavigationLink(destination: PlayerView(title: "\(shown.name) \(ep.name)", urlString: ep.url)) {
                                    Text(ep.name).font(.subheadline).lineLimit(1)
                                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                                        .background(Color.orange.opacity(0.15)).cornerRadius(8)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }.padding()
        }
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

    private func infoLine(_ label: String, _ value: String) -> some View {
        Group {
            if !value.isEmpty {
                Text("\(label)：\(value)").font(.caption).foregroundColor(.secondary).lineLimit(2)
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
                } else if loading && channels.isEmpty {
                    ProgressView("加载频道…")
                } else if let errorText = errorText, channels.isEmpty {
                    VStack(spacing: 10) {
                        Text(errorText).foregroundColor(.secondary)
                        Button("重试") { Task { await reload() } }
                    }
                } else {
                    List {
                        ForEach(groups, id: \.self) { group in
                            Section(header: Text(group)) {
                                ForEach(filtered.filter { $0.group == group }) { channel in
                                    NavigationLink(destination: PlayerView(title: channel.name, urlString: channel.url)) {
                                        HStack(spacing: 10) {
                                            AsyncImage(url: URL(string: channel.logo)) { image in
                                                image.resizable().scaledToFit()
                                            } placeholder: {
                                                Text("📺")
                                            }.frame(width: 36, height: 36)
                                            Text(channel.name)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .searchable(text: $keyword, prompt: "搜索频道")
                }
            }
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

// MARK: - 播放器

struct PlayerView: View {
    var title: String
    var urlString: String
    @State private var player: AVPlayer?

    var body: some View {
        VStack {
            if let player = player {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("播放地址无效").foregroundColor(.secondary)
            }
        }
        .background(Color.black)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if player == nil, let url = URL(string: urlString) {
                let p = AVPlayer(url: url)
                player = p
                p.play()
            }
        }
        .onDisappear {
            player?.pause()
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
                Section(header: Text("我的源")) {
                    if store.sources.isEmpty {
                        Text("还没有添加源").foregroundColor(.secondary)
                    }
                    ForEach(store.sources) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(source.name)
                                Spacer()
                                Text(source.type.rawValue).font(.caption)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.18)).cornerRadius(6)
                            }
                            Text(source.url).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                    .onDelete { offsets in store.delete(at: offsets) }
                }
                Section {
                    Button {
                        showingAdd = true
                    } label: {
                        Label("添加源", systemImage: "plus.circle.fill")
                    }
                }
                Section(header: Text("关于"), footer: Text("CatTV iOS 版不内置任何片源，所有内容来自你自己添加的源。请只添加你有权使用的源。")) {
                    HStack { Text("版本"); Spacer(); Text("1.1.0").foregroundColor(.secondary) }
                }
            }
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
