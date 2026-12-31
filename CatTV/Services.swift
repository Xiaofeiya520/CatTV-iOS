import Foundation

enum ServiceError: LocalizedError {
    case badURL
    case badData
    var errorDescription: String? {
        switch self {
        case .badURL: return "源地址无效"
        case .badData: return "源返回的数据无法解析"
        }
    }
}

/// 链接里带中文/空格（如 单仓聚合.json）时先编码，否则 URL(string:) 为 nil 加载不出来
func normalizedURLString(_ raw: String) -> String {
    var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.contains("://") { t = "https://" + t }
    if URL(string: t) != nil { return t }
    var allowed = CharacterSet.urlQueryAllowed
    allowed.insert(charactersIn: ":/?#[]@!$&'()*+,;=%")
    return t.addingPercentEncoding(withAllowedCharacters: allowed) ?? t
}

private func stringValue(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return ""
}

struct CMSPage {
    var categories: [CMSCategory]
    var items: [VodItem]
    var pageCount: Int
}

enum FastNet {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 128 * 1024 * 1024)
        return URLSession(configuration: config)
    }()
}

enum CMSService {
    static func fetch(base: String, page: Int, categoryID: String?, keyword: String?) async throws -> CMSPage {
        if PandaBuiltin.isDrpy(base) {
            return try await fetchDrpy(key: PandaBuiltin.key(from: base), page: page,
                                       categoryID: categoryID, keyword: keyword)
        }
        var query: [String: String] = ["ac": "detail", "pg": String(page)]
        if let categoryID = categoryID, !categoryID.isEmpty { query["t"] = categoryID }
        if let keyword = keyword, !keyword.isEmpty { query["wd"] = keyword }
        let json = try await request(base: base, query: query)
        var page = parse(json)
        if page.categories.isEmpty {
            // 部分 CMS 的 detail 接口不返回分类，改用 list 接口拉分类
            if let listJSON = try? await request(base: base, query: ["ac": "list"]) {
                page.categories = parse(listJSON).categories
            }
        }
        return page
    }

    static func fetchDetail(base: String, id: String) async throws -> VodItem? {
        if PandaBuiltin.isDrpy(base) {
            let key = PandaBuiltin.key(from: base)
            let result = try await DrpyRuntime.shared.call(key: key, action: "detail", input: id)
            return drpyItem(result, key: key, detail: true)
        }
        let json = try await request(base: base, query: ["ac": "detail", "ids": id])
        return parse(json).items.first
    }

    // MARK: Panda 内置源（DRPY）

    private static func fetchDrpy(key: String, page: Int, categoryID: String?,
                                  keyword: String?) async throws -> CMSPage {
        let action: String
        if let keyword = keyword, !keyword.isEmpty { action = "search" }
        else if let categoryID = categoryID, !categoryID.isEmpty { action = "category" }
        else { action = "home" }
        let result = try await DrpyRuntime.shared.call(
            key: key, action: action, page: page,
            category: categoryID ?? "", keyword: keyword ?? "")
        let list = (result["list"] as? [[String: Any]]) ?? []
        let items = list.map { drpyItem($0, key: key, detail: false) }
            .filter { !$0.name.isEmpty }
        let pageCount = Int(stringValue(result["pagecount"])) ?? page
        return CMSPage(categories: PandaBuiltin.categories(for: key),
                       items: items, pageCount: max(pageCount, page))
    }

    private static func drpyItem(_ v: [String: Any], key: String, detail: Bool) -> VodItem {
        var playURL = stringValue(v["vod_play_url"])
        if detail && !playURL.isEmpty {
            // 非直链集地址（脚本 lazy 令牌）包装成 drpyplay://，播放时再解析
            playURL = playURL.components(separatedBy: "$$$").map { group in
                group.components(separatedBy: "#").map { part in
                    guard let dollar = part.firstIndex(of: "$") else { return part }
                    let name = String(part[part.startIndex..<dollar])
                    let token = String(part[part.index(after: dollar)...])
                    if token.hasPrefix("http") { return part }
                    let encoded = token.addingPercentEncoding(
                        withAllowedCharacters: .alphanumerics) ?? token
                    return name + "$drpyplay://" + key + "/" + encoded
                }.joined(separator: "#")
            }.joined(separator: "$$$")
        }
        return VodItem(
            id: stringValue(v["vod_id"]),
            name: stringValue(v["vod_name"]),
            pic: stringValue(v["vod_pic"]),
            remarks: stringValue(v["vod_remarks"]),
            year: stringValue(v["vod_year"]),
            area: stringValue(v["vod_area"]),
            actor: stringValue(v["vod_actor"]),
            director: stringValue(v["vod_director"]),
            content: stripHTML(stringValue(v["vod_content"])),
            typeName: stringValue(v["type_name"]),
            playFrom: stringValue(v["vod_play_from"]),
            playURL: playURL,
            score: stringValue(v["vod_score"]),
            lang: stringValue(v["vod_lang"]),
            duration: stringValue(v["vod_duration"]))
    }

    /// 解析 drpyplay:// 集地址为真实媒体地址 + 请求头（脚本 lazy）
    static func resolveDrpyPlay(_ urlString: String) async throws -> (url: String, headers: [String: String]) {
        let rest = String(urlString.dropFirst("drpyplay://".count))
        guard let slash = rest.firstIndex(of: "/") else { throw ServiceError.badURL }
        let key = String(rest[rest.startIndex..<slash])
        let encoded = String(rest[rest.index(after: slash)...])
        let token = encoded.removingPercentEncoding ?? encoded
        let result = try await DrpyRuntime.shared.call(key: key, action: "lazy", input: token)
        let url = stringValue(result["url"])
        guard url.hasPrefix("http") else {
            throw DrpyError.message("内置源没有返回可播放地址")
        }
        var headers: [String: String] = [:]
        if let raw = (result["header"] as? [String: Any]) ?? (result["headers"] as? [String: Any]) {
            for (name, value) in raw { headers[name] = stringValue(value) }
        }
        return (url, headers)
    }

    private static func request(base: String, query: [String: String]) async throws -> [String: Any] {
        let trimmed = normalizedURLString(base)
        guard var components = URLComponents(string: trimmed) else { throw ServiceError.badURL }
        var items = components.queryItems ?? []
        for (k, v) in query { items.append(URLQueryItem(name: k, value: v)) }
        components.queryItems = items
        guard let url = components.url else { throw ServiceError.badURL }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        let (data, _) = try await FastNet.session.data(for: req)
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { throw ServiceError.badData }
        return dict
    }

    private static func parse(_ json: [String: Any]) -> CMSPage {
        var categories: [CMSCategory] = []
        if let classes = json["class"] as? [[String: Any]] {
            for c in classes {
                let cid = stringValue(c["type_id"])
                let name = stringValue(c["type_name"])
                if !cid.isEmpty && !name.isEmpty {
                    categories.append(CMSCategory(id: cid, name: name))
                }
            }
        }
        var items: [VodItem] = []
        if let list = json["list"] as? [[String: Any]] {
            for v in list {
                items.append(VodItem(
                    id: stringValue(v["vod_id"]),
                    name: stringValue(v["vod_name"]),
                    pic: stringValue(v["vod_pic"]),
                    remarks: stringValue(v["vod_remarks"]),
                    year: stringValue(v["vod_year"]),
                    area: stringValue(v["vod_area"]),
                    actor: stringValue(v["vod_actor"]),
                    director: stringValue(v["vod_director"]),
                    content: stripHTML(stringValue(v["vod_content"])),
                    typeName: stringValue(v["type_name"]),
                    playFrom: stringValue(v["vod_play_from"]),
                    playURL: stringValue(v["vod_play_url"]),
                    score: stringValue(v["vod_score"]),
                    lang: stringValue(v["vod_lang"]),
                    duration: stringValue(v["vod_duration"])
                ))
            }
        }
        let pageCount = Int(stringValue(json["pagecount"])) ?? 1
        return CMSPage(categories: categories, items: items, pageCount: max(pageCount, 1))
    }

    /// 是否可直接给 AVPlayer 播放的直链（m3u8/mp4/mov 等）
    static func isDirectMedia(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".mov")
            || lower.contains(".m4v") || lower.contains("index.m3u8")
    }

    static func playGroups(from item: VodItem) -> [PlayGroup] {
        let fromNames = item.playFrom.components(separatedBy: "$$$")
        let urlGroups = item.playURL.components(separatedBy: "$$$")
        var groups: [PlayGroup] = []
        for (index, groupString) in urlGroups.enumerated() {
            var episodes: [Episode] = []
            for part in groupString.components(separatedBy: "#") {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                if let dollar = trimmed.firstIndex(of: "$") {
                    let name = String(trimmed[trimmed.startIndex..<dollar])
                    var url = String(trimmed[trimmed.index(after: dollar)...])
                        .trimmingCharacters(in: .whitespaces)
                    // 地址里可能带中文/空格，未编码时 URL(string:) 会失败导致加载不出来
                    if URL(string: url) == nil {
                        url = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url
                    }
                    if url.hasPrefix("http") || url.hasPrefix("drpyplay://") {
                        episodes.append(Episode(name: name.isEmpty ? "播放" : name, url: url))
                    }
                } else if trimmed.hasPrefix("http") {
                    episodes.append(Episode(name: "播放", url: trimmed))
                }
            }
            if !episodes.isEmpty {
                let name = index < fromNames.count && !fromNames[index].isEmpty ? fromNames[index] : "线路\(index + 1)"
                groups.append(PlayGroup(name: name, episodes: episodes))
            }
        }
        // 关键修复：很多 CMS 第一条线路是分享页/HTML（如 liangzi 的 /share/ 地址、
        // 芒果/腾讯网页），AVPlayer 播不了，之前默认选第一条导致「加载不出来视频」。
        // 直链线路（m3u8/mp4）排前面；只有非直链时才保留非直链。
        let direct = groups.filter { $0.episodes.contains {
            isDirectMedia($0.url) || $0.url.hasPrefix("drpyplay://") } }
        if !direct.isEmpty {
            // 组内也把直链集排前面无关顺序，只保留直链集避免点到分享页
            return direct.map { group in
                PlayGroup(name: group.name,
                          episodes: group.episodes.filter {
                              isDirectMedia($0.url) || $0.url.hasPrefix("drpyplay://") })
            }.filter { !$0.episodes.isEmpty }
        }
        return groups
    }

    private static func stripHTML(_ text: String) -> String {
        var result = text
        while let start = result.range(of: "<"), let end = result.range(of: ">", range: start.upperBound..<result.endIndex) {
            result.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return result.replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum LiveService {
    static func fetch(urlString: String) async throws -> [LiveChannel] {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        guard let url = URL(string: trimmed) else { throw ServiceError.badURL }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 12
        let (data, _) = try await FastNet.session.data(for: req)
        guard let text = String(data: data, encoding: .utf8) else { throw ServiceError.badData }
        return parse(text)
    }

    static func parse(_ text: String) -> [LiveChannel] {
        var channels: [LiveChannel] = []
        var pendingName = ""
        var pendingGroup = "未分组"
        var pendingLogo = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                pendingGroup = attribute("group-title", in: line) ?? "未分组"
                pendingLogo = attribute("tvg-logo", in: line) ?? ""
                if let comma = line.lastIndex(of: ",") {
                    pendingName = String(line[line.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    pendingName = ""
                }
            } else if line.contains(",http") && !line.hasPrefix("#") {
                // TXT 直播格式：频道名,http://...（可能多线路 # 分隔）
                if let comma = line.firstIndex(of: ",") {
                    let name = String(line[line.startIndex..<comma]).trimmingCharacters(in: .whitespaces)
                    let rest = String(line[line.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
                    let urls = cleanURLs(rest)
                    if let first = urls.first, !name.isEmpty {
                        channels.append(LiveChannel(name: name, group: pendingGroup, url: first, logo: pendingLogo, urls: urls))
                    }
                }
            } else if line.hasPrefix("http") {
                let name = pendingName.isEmpty ? "频道\(channels.count + 1)" : pendingName
                let urls = cleanURLs(line)
                if let first = urls.first {
                    channels.append(LiveChannel(name: name, group: pendingGroup, url: first, logo: pendingLogo, urls: urls))
                }
                pendingName = ""; pendingGroup = "未分组"; pendingLogo = ""
            }
        }
        return dedupe(channels)
    }

    /// 清理直播地址：多线路 # 分隔、去掉 $ 后附加参数、去空格
    private static func cleanURLs(_ raw: String) -> [String] {
        raw.components(separatedBy: "#").compactMap { part in
            var u = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if let dollar = u.firstIndex(of: "$") { u = String(u[u.startIndex..<dollar]) }
            u = u.trimmingCharacters(in: .whitespaces)
            guard u.hasPrefix("http") else { return nil }
            if URL(string: u) == nil {
                u = u.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? u
            }
            return u
        }
    }

    /// 同名同组频道合并为一条，多条线路保留，播放失败自动换下一条
    private static func dedupe(_ channels: [LiveChannel]) -> [LiveChannel] {
        var order: [String] = []
        var map: [String: LiveChannel] = [:]
        for ch in channels {
            let key = ch.group + "|" + ch.name.replacingOccurrences(of: " ", with: "").lowercased()
            if var existing = map[key] {
                for u in ch.allURLs where !existing.urls.contains(u) { existing.urls.append(u) }
                if existing.logo.isEmpty { existing.logo = ch.logo }
                map[key] = existing
            } else {
                var copy = ch
                if copy.urls.isEmpty { copy.urls = [copy.url] }
                map[key] = copy
                order.append(key)
            }
        }
        return order.compactMap { map[$0] }
    }

    private static func attribute(_ key: String, in line: String) -> String? {
        guard let range = line.range(of: key + "=\"") else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let value = String(rest[rest.startIndex..<end])
        return value.isEmpty ? nil : value
    }
}

// MARK: - TVBox / FongMi JSON 配置

struct TVBoxImportResult {
    var cmsSites: [MediaSource] = []
    var liveSources: [MediaSource] = []
    var danmakuSources: [MediaSource] = []
    var skipped: Int = 0
    var totalSites: Int = 0
}

enum TVBoxService {
    /// 输入可以是配置 URL，也可以是直接粘贴的 JSON 文本
    static func load(input: String) async throws -> TVBoxImportResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8) else { throw ServiceError.badData }
            return try parse(data: data, baseURL: nil)
        }
        guard let url = URL(string: normalizedURLString(trimmed)) else { throw ServiceError.badURL }
        // raw.githubusercontent 在没开 VPN 的手机上经常连不上（iPad 开 VPN 能加载、
        // 手机不行就是这个原因）。原链接失败时自动换 GitHub 镜像重试。
        var candidates = [url]
        let host = url.host ?? ""
        if host.contains("raw.githubusercontent.com") || host == "github.com" {
            for prefix in ["https://gh-proxy.com/", "https://ghproxy.net/"] {
                if let mirror = URL(string: prefix + url.absoluteString) {
                    candidates.append(mirror)
                }
            }
        }
        var lastError: Error = ServiceError.badData
        for candidate in candidates {
            do {
                var req = URLRequest(url: candidate)
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 20
                req.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, _) = try await URLSession.shared.data(for: req)
                return try parse(data: data, baseURL: url)
            } catch { lastError = error }
        }
        throw lastError
    }

    static func parse(data: Data, baseURL: URL?) throws -> TVBoxImportResult {
        var text = String(data: data, encoding: .utf8) ?? ""
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \t\r\n"))
        // 配置被网页外壳包住时，截取第一个 { 到最后一个 }
        if !text.hasPrefix("{"), let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}") {
            text = String(text[first...last])
        }
        // 去掉整行 // 注释（部分 TVBox 配置带注释）
        text = text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        guard let clean = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: clean),
              let dict = obj as? [String: Any] else { throw ServiceError.badData }
        var result = TVBoxImportResult()
        if let sites = dict["sites"] as? [[String: Any]] {
            result.totalSites = sites.count
            for site in sites {
                let type = Int(stringValue(site["type"])) ?? -1
                let name = stringValue(site["name"]).isEmpty ? stringValue(site["key"]) : stringValue(site["name"])
                var api = stringValue(site["api"]).trimmingCharacters(in: .whitespaces)
                // api 相对地址/缺协议时补全；XML 入口去掉 /at/xml 走 JSON 接口
                if !api.isEmpty && !api.hasPrefix("http") && !api.hasPrefix("csp_") {
                    if let base = baseURL, let resolved = URL(string: api, relativeTo: base)?.absoluteString,
                       resolved.hasPrefix("http") {
                        api = resolved
                    } else if api.contains(".") && api.contains("/") {
                        api = "https://" + api
                    }
                }
                if api.hasSuffix("/at/xml") { api = String(api.dropLast("/at/xml".count)) }
                if api.hasSuffix("/at/xml/") { api = String(api.dropLast("/at/xml/".count)) }
                // type=1 苹果CMS；部分配置 type 缺失/写错但 api 是苹果CMS 接口也导入，
                // 不然导入成功却一个点播源都没有；type=3 JS/JAR 仍跳过
                let looksCMS = api.contains("api.php/provide/vod") || api.contains("/provide/vod")
                if api.hasPrefix("http") && (type == 1 || (type != 3 && looksCMS)) {
                    result.cmsSites.append(MediaSource(name: name.isEmpty ? "CMS站点" : name, url: api, type: .cms))
                } else {
                    result.skipped += 1
                }
            }
        }
        if let lives = dict["lives"] as? [[String: Any]] {
            for live in lives {
                var url = stringValue(live["url"]).trimmingCharacters(in: .whitespaces)
                if url.isEmpty { continue }
                if !url.hasPrefix("http"), let base = baseURL,
                   let resolved = URL(string: url, relativeTo: base)?.absoluteString {
                    url = resolved
                }
                guard url.hasPrefix("http") else { continue }
                let name = stringValue(live["name"]).isEmpty ? "直播" : stringValue(live["name"])
                result.liveSources.append(MediaSource(name: name, url: url, type: .live))
            }
        }
        if let danmaku = dict["danmaku"] as? String, !danmaku.isEmpty {
            result.danmakuSources.append(MediaSource(name: "配置弹幕", url: danmaku, type: .danmaku))
        }
        if result.totalSites == 0 && result.liveSources.isEmpty { throw ServiceError.badData }
        return result
    }
}

// MARK: - 聚合搜索 / 源测试 / 分辨率探测

enum AggregateSearch {
    static func search(keyword: String, sources: [MediaSource]) async -> [VodItem] {
        await withTaskGroup(of: [VodItem].self) { group in
            for source in sources {
                group.addTask {
                    guard let page = try? await CMSService.fetch(base: source.url, page: 1, categoryID: nil, keyword: keyword) else { return [] }
                    return page.items.map { item in
                        var copy = item
                        copy.sourceName = source.name
                        copy.sourceURL = source.url
                        copy.id = source.url + "|" + item.id
                        return copy
                    }
                }
            }
            var all: [VodItem] = []
            for await items in group { all.append(contentsOf: items) }
            // 有些源不按关键词过滤、直接返回最新列表，导致搜《美顺与长生》
            // 后面混进一堆无关影视。只保留片名/演员/导演真匹配的，完全匹配排前面。
            let kw = keyword.lowercased().replacingOccurrences(of: " ", with: "")
            if kw.isEmpty { return all }
            var exact: [VodItem] = []
            var matched: [VodItem] = []
            for item in all {
                let name = item.name.lowercased().replacingOccurrences(of: " ", with: "")
                if name == kw {
                    exact.append(item)
                } else if name.contains(kw) || item.actor.lowercased().contains(kw)
                            || item.director.lowercased().contains(kw) {
                    matched.append(item)
                }
            }
            return exact + matched
        }
    }
}

enum SourceTester {
    static func test(_ source: MediaSource) async -> Bool {
        switch source.type {
        case .cms:
            return (try? await CMSService.fetch(base: source.url, page: 1, categoryID: nil, keyword: nil)) != nil
        case .live:
            if let channels = try? await LiveService.fetch(urlString: source.url) { return !channels.isEmpty }
            return false
        case .danmaku:
            return await DanmakuService.test(base: source.url)
        case .tvbox:
            return (try? await TVBoxService.load(input: source.url)) != nil
        case .cloud:
            return await CloudService.test(source)
        }
    }
}

enum ResolutionProbe {
    /// 请求 m3u8 清单，解析 RESOLUTION 取最高，返回如 1080P；探测不到返回 nil，不编造
    static func probe(urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 12
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return nil }
        var bestHeight = 0
        var variants: [String] = []
        let lines = text.components(separatedBy: .newlines)
        for (index, line) in lines.enumerated() {
            if line.contains("#EXT-X-STREAM-INF"), let range = line.range(of: "RESOLUTION=") {
                let rest = line[range.upperBound...]
                let size = rest.prefix { $0.isNumber || $0 == "x" }
                let parts = size.split(separator: "x")
                if parts.count == 2, let h = Int(parts[1]) { bestHeight = max(bestHeight, h) }
                // 记住子清单地址，必要时深入一层
                if index + 1 < lines.count {
                    let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
                    if !next.isEmpty && !next.hasPrefix("#") {
                        if next.hasPrefix("http") { variants.append(next) }
                        else if let resolved = URL(string: next, relativeTo: url)?.absoluteString { variants.append(resolved) }
                    }
                }
            }
        }
        if bestHeight > 0 { return label(height: bestHeight) }
        // 主清单没写 RESOLUTION 时，深入第一个子清单再看（部分源子清单含分辨率信息）
        if let first = variants.first, first != urlString {
            return await probe(urlString: first)
        }
        return nil
    }

    static func label(height: Int) -> String {
        switch height {
        case 2000...: return "4K"
        case 1300...: return "2K"
        case 1000...: return "1080P"
        case 700...: return "720P"
        case 460...: return "480P"
        default: return "\(height)P"
        }
    }
}

// MARK: - 弹幕（弹弹play兼容 API + TVBox 模板地址）

enum DanmakuService {
    static func test(base: String) async -> Bool {
        if base.contains("{name}") { return true }
        let root = apiRoot(base)
        guard let url = URL(string: root + "/api/v2/search/anime?keyword=test") else { return false }
        var req = URLRequest(url: url); req.timeoutInterval = 12
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode < 500
    }

    /// 去掉尾部 /api/v2/... 等，得到 API 根（可含 token 路径段，如 https://host/87654321）
    static func apiRoot(_ base: String) -> String {
        var root = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !root.contains("://") { root = "https://" + root }
        while root.hasSuffix("/") { root.removeLast() }
        if let range = root.range(of: "/api/v2") { root = String(root[root.startIndex..<range.lowerBound]) }
        return root
    }

    static func fetch(base: String, title: String, episode: String) async -> [DanmakuItem] {
        if base.contains("{name}") {
            return await fetchTemplate(base: base, title: title, episode: episode)
        }
        return await fetchDandan(base: base, title: title, episode: episode)
    }

    private static func fetchTemplate(base: String, title: String, episode: String) async -> [DanmakuItem] {
        let epNumber = episode.filter { $0.isNumber }
        var urlString = base
            .replacingOccurrences(of: "{name}", with: title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title)
            .replacingOccurrences(of: "{episode}", with: epNumber.isEmpty ? "1" : epNumber)
        if urlString.contains("127.0.0.1") || urlString.contains("localhost") {
            // TVBox 本地代理模板在 iOS 上不可用，需用户在设置里换成自己的弹幕 API
            return []
        }
        if !urlString.contains("://") { urlString = "https://" + urlString }
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url); req.timeoutInterval = 15
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        return parseDanmakuData(data)
    }

    private static func fetchDandan(base: String, title: String, episode: String) async -> [DanmakuItem] {
        let root = apiRoot(base)
        let epNumber = Int(episode.filter { $0.isNumber }) ?? 1
        // 1) match 匹配剧集
        var commentID: String?
        if let matchURL = URL(string: root + "/api/v2/match") {
            var req = URLRequest(url: matchURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 15
            let body: [String: Any] = ["fileName": "\(title) 第\(epNumber)集", "fileHash": "", "fileSize": 0, "videoDuration": 0, "matchMode": "hashAndFileName"]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let matches = obj["matches"] as? [[String: Any]], let first = matches.first {
                commentID = stringValue(first["episodeId"])
                if commentID?.isEmpty == true { commentID = nil }
            }
        }
        // 2) 没匹配到则 search + 取剧集列表
        if commentID == nil {
            let keyword = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
            if let searchURL = URL(string: root + "/api/v2/search/anime?keyword=" + keyword),
               let (data, _) = try? await URLSession.shared.data(from: searchURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let animes = obj["animes"] as? [[String: Any]], let anime = animes.first {
                let animeID = stringValue(anime["animeId"])
                if !animeID.isEmpty, let bangumiURL = URL(string: root + "/api/v2/bangumi/" + animeID),
                   let (bData, _) = try? await URLSession.shared.data(from: bangumiURL),
                   let bObj = try? JSONSerialization.jsonObject(with: bData) as? [String: Any],
                   let bangumi = bObj["bangumi"] as? [String: Any],
                   let episodes = bangumi["episodes"] as? [[String: Any]] {
                    let target = episodes.first { Int(stringValue($0["episodeNumber"])) == epNumber }
                        ?? (epNumber >= 1 && epNumber <= episodes.count ? episodes[epNumber - 1] : episodes.first)
                    if let target = target { commentID = stringValue(target["episodeId"]) }
                }
            }
        }
        guard let cid = commentID, !cid.isEmpty,
              let commentURL = URL(string: root + "/api/v2/comment/" + cid + "?withRelated=true") else { return [] }
        var req = URLRequest(url: commentURL); req.timeoutInterval = 20
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        return parseDanmakuData(data)
    }

    /// 解析弹弹play comment JSON（comments[].p="时间,模式,颜色,...", m=文本）或通用数组/XML
    static func parseDanmakuData(_ data: Data) -> [DanmakuItem] {
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            var list: [[String: Any]] = []
            if let dict = obj as? [String: Any] {
                if let comments = dict["comments"] as? [[String: Any]] { list = comments }
                else if let arr = dict["data"] as? [[String: Any]] { list = arr }
            } else if let arr = obj as? [[String: Any]] { list = arr }
            var items: [DanmakuItem] = []
            for c in list {
                let text = stringValue(c["m"]).isEmpty ? stringValue(c["text"]) : stringValue(c["m"])
                if text.isEmpty { continue }
                var time = Double(stringValue(c["time"])) ?? 0
                var mode = 1
                var color: UInt32 = 0xFFFFFF
                let p = stringValue(c["p"])
                if !p.isEmpty {
                    let parts = p.split(separator: ",")
                    if parts.count >= 1 { time = Double(parts[0]) ?? time }
                    if parts.count >= 2 { mode = Int(parts[1]) ?? 1 }
                    if parts.count >= 3 { color = UInt32(parts[2]) ?? 0xFFFFFF }
                }
                items.append(DanmakuItem(time: time, text: text, color: color, mode: mode))
            }
            if !items.isEmpty { return items.sorted { $0.time < $1.time } }
        }
        // B站式 XML: <d p="时间,模式,字号,颜色,...">文本</d>
        if let text = String(data: data, encoding: .utf8), text.contains("<d ") {
            var items: [DanmakuItem] = []
            let pattern = "<d p=\"([^\"]*)\"[^>]*>([^<]*)</d>"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = text as NSString
                for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let p = ns.substring(with: match.range(at: 1))
                    let body = ns.substring(with: match.range(at: 2))
                    let parts = p.split(separator: ",")
                    let time = parts.count >= 1 ? (Double(parts[0]) ?? 0) : 0
                    let mode = parts.count >= 2 ? (Int(parts[1]) ?? 1) : 1
                    let color = parts.count >= 4 ? (UInt32(parts[3]) ?? 0xFFFFFF) : 0xFFFFFF
                    if !body.isEmpty { items.append(DanmakuItem(time: time, text: body, color: color, mode: mode)) }
                }
            }
            return items.sorted { $0.time < $1.time }
        }
        return []
    }
}
