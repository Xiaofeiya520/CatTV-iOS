import Foundation
import CryptoKit
import Compression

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
            || lower.contains(".m4v") || HLSAdFilter.looksLikeHLS(lower)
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
        let epNumber = String(PlatformDanmakuService.danmakuEpisodeNumber(episode))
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
        let epNumber = PlatformDanmakuService.danmakuEpisodeNumber(episode)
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

// MARK: - 五大平台弹幕（腾讯/爱奇艺/优酷/芒果TV/B站）
//
// 对集逻辑移植自 PandaTv（https://github.com/7788dev/PandaTv，MIT License，
// Copyright (c) 2026 7788dev）的 src/main/danmu/matcher.ts、service.ts 与
// sources/{tencent,iqiyi,youku,mango,bilibili}.ts；PandaTv 的 matcher 本身
// 又改编自 huangxd-/danmu_api 的 utils/common-util.js。接口请求与弹幕解析
// 沿用本文件原有实现，仅把「搜片候选打分 / 选集」换成 PandaTv 的算法：
// 五平台统一产出 Candidate（标题/年份/类型/集数/别名）与 EpisodeLink
// （集号/集名/id），共用 scoreCandidate 选片、pickEpisode 选集，不再各平台
// 用「标题包含 + 集名字符串里抠数字」猜集（日期/期数/上中下/中文数字都会错）。
// 与 PandaTv 的差异（调用方信息更少）：无别名/首选平台输入，类型与年份由
// 播放器从 CMS 元数据传入，缺失时按集名/集数推断；五平台结果合并去重
// （PandaTv 只取一个平台），故每平台只试打分前 3 的候选、选不到集或无弹幕
// 再试下一个，避免错片弹幕混入。

enum PlatformDanmakuService {

// MARK: 类型（对应 PandaTv danmu/types.ts 的 DanmuCandidate/DanmuEpisodeLink）

enum MediaKind {
case movie, tv, anime, variety, doc, unknown
/// scoreCandidate 里与候选 type 比对的中文类型名（mapMediaTypeToChinese）
var chineseName: String? {
switch self {
case.movie: return "电影"
case.tv: return "电视剧"
case.anime: return "动漫"
case.variety: return "综艺"
case.doc: return "纪录片"
case.unknown: return nil
}
}
}

struct Candidate {
var mediaId: String
var title: String
var year: Int? = nil
var type: String? = nil
var episodeCount: Int? = nil
var aliases: [String] = []
/// 平台附加 id（爱奇艺 playQipuId 等）
var extra: String = ""
}

struct EpisodeLink {
/// 平台给的集号：标题解析优先、平台序号其次，解析不出为 nil（爱奇艺）
var number: Int?
var title: String
/// 平台视频 id（B站为 "cid|aid"）
var id: String
var duration: Double = 0
}

struct Query {
var title: String
var year: Int?
var kind: MediaKind
/// 目标集号（集名解析不出时用播放器集序号兜底）
var episode: Int
var episodeTitle: String
}

/// 集名标签（PandaTv matcher.issueLabel + extractEpisodeNumberFromTitle）：
/// 播放器选集高亮/同集判定也用它，保证标题、网格、弹幕对同一集的理解一致。
struct EpisodeLabel {
var date: String? = nil // 综艺播出日期 yyyyMMdd
var issue: Int? = nil // 第X期 的 X
var part: String? = nil // 上/中/下
var edition: String? = nil // 先导/加更/花絮…等非正片版别
var number: Int? = nil // 第X集/EPx/纯数字 解析出的集号
var normalizedTitle: String = ""
}

// MARK: 入口

/// year/typeName/episodeIndex/episodeCount 由播放器传入（CMS 元数据），
/// 用于同名不同年、电影与剧集、综艺期数的区分；缺失时按集名推断。
static func fetch(title: String, episode: String, year: String = "",
typeName: String = "", episodeIndex: Int = 0,
episodeCount: Int = 0) async -> [DanmakuItem] {
var cleanTitle = sanitizeSearchKeyword(title)
guard !cleanTitle.isEmpty else { return []}
var queryYear = parseYear(year)
// 片名尾部的（2024）/是年份标注不是片名：抽出来当年份，
// 否则搜片关键词带年份、与平台候选标题也对不上
if let groups = regexGroups(#"^(.*?)\s*[（(【\[]\s*((?:19|20)\d{2})\s*[）)】\]]\s*$"#,
in: cleanTitle),
let name = groups[1],!name.isEmpty, let y = groups[2].flatMap({ Int($0)}) {
cleanTitle = name.trimmingCharacters(in:.whitespaces)
if queryYear == nil { queryYear = y}
}
let label = episodeLabel(episode)
let epNumber = [label.number, label.issue, episodeIndex > 0 ? episodeIndex : nil]
.compactMap { $0}.first(where: { $0 > 0}) ?? 1
let kind = mediaKind(typeName: typeName, episodeTitle: episode,
episodeNumber: epNumber, episodeCount: episodeCount)
let query = Query(title: cleanTitle, year: queryYear, kind: kind,
episode: epNumber, episodeTitle: episode)
var all: [DanmakuItem] = []
await withTaskGroup(of: [DanmakuItem].self) { group in
group.addTask {
await PlatformDanmakuService.fetchPlatform(
query: query,
search: { await PlatformDanmakuService.searchMango(keyword: $0)},
episodes: { await PlatformDanmakuService.mangoEpisodes(candidate: $0)},
comments: { await PlatformDanmakuService.mangoComments(candidate: $0, link: $1)})
}
group.addTask {
await PlatformDanmakuService.fetchPlatform(
query: query,
search: { await PlatformDanmakuService.searchBilibili(keyword: $0)},
episodes: { await PlatformDanmakuService.bilibiliEpisodes(candidate: $0)},
comments: { await PlatformDanmakuService.bilibiliComments(link: $1)})
}
group.addTask {
await PlatformDanmakuService.fetchPlatform(
query: query,
search: { await PlatformDanmakuService.searchTencent(keyword: $0)},
episodes: { await PlatformDanmakuService.tencentEpisodes(candidate: $0)},
comments: { await PlatformDanmakuService.tencentComments(link: $1)})
}
group.addTask {
await PlatformDanmakuService.fetchPlatform(
query: query,
search: { await PlatformDanmakuService.searchYouku(keyword: $0)},
episodes: { await PlatformDanmakuService.youkuEpisodes(candidate: $0)},
comments: { await PlatformDanmakuService.youkuComments(link: $1)})
}
group.addTask {
await PlatformDanmakuService.fetchPlatform(
query: query,
search: { await PlatformDanmakuService.searchIqiyi(keyword: $0)},
episodes: { await PlatformDanmakuService.iqiyiEpisodes(candidate: $0)},
comments: { await PlatformDanmakuService.iqiyiComments(link: $1)})
}
for await items in group { all.append(contentsOf: items)}
}
// 去重：同一 30 秒桶内相同文本只留一条（多平台重复弹幕很多）
var seen = Set<String>()
var deduped: [DanmakuItem] = []
for item in all.sorted(by: { $0.time < $1.time}) {
let text = item.text.trimmingCharacters(in:.whitespacesAndNewlines)
if text.isEmpty || item.time < 0 { continue}
let key = "\(Int(item.time / 30)):\(text)"
if seen.contains(key) { continue}
seen.insert(key)
deduped.append(DanmakuItem(time: item.time, text: text, color: item.color, mode: item.mode))
}
// 太多时均匀抽稀，避免渲染卡顿
let cap = 8000
if deduped.count > cap {
let step = Double(deduped.count) / Double(cap)
var thinned: [DanmakuItem] = []
var i = 0.0
while Int(i) < deduped.count {
thinned.append(deduped[Int(i)])
i += step
}
return thinned
}
return deduped
}

/// 单平台流程（PandaTv service.ts）：搜片→scoreCandidate 排名→逐个候选
/// 对集拉弹幕，第一个有弹幕的胜出；带季数搜不到时去掉季数后缀再搜一次
/// （打分仍按原片名，季数守卫在 scoreCandidate/titleMatches 里）。
private static func fetchPlatform(
query: Query,
search: (String) async -> [Candidate],
episodes: (Candidate) async -> [EpisodeLink],
comments: (Candidate, EpisodeLink) async -> [DanmakuItem]
) async -> [DanmakuItem] {
func ranked(_ candidates: [Candidate]) -> [Candidate] {
var seen = Set<String>()
return candidates
.map { (candidate: $0, score: scoreCandidate(candidate: $0, query: query))}
.filter { $0.score >= 0 && seen.insert($0.candidate.mediaId).inserted}
.sorted { $0.score > $1.score}
.prefix(3)
.map { $0.candidate}
}
var candidates = ranked(await search(query.title))
if candidates.isEmpty {
let seasonless = stripSeasonSuffix(query.title)
if !seasonless.isEmpty && seasonless != query.title {
candidates = ranked(await search(seasonless))
}
}
for candidate in candidates {
let links = await episodes(candidate)
guard let link = pickEpisode(links: links, query: query,
candidateType: candidate.type) else { continue}
let items = await comments(candidate, link)
if !items.isEmpty { return items}
}
return []
}

private static func parseYear(_ raw: String) -> Int? {
guard let groups = regexGroups(#"((?:19|20)\d{2})"#, in: raw),
let text = groups[1], let year = Int(text) else { return nil}
return year
}

/// CMS typeName → MediaKind；没有类型时按集名/集数推断（正片=电影，
/// 多集或集号>1 不是电影），推断不出保持 unknown，选集时再看候选类型。
private static func mediaKind(typeName: String, episodeTitle: String,
episodeNumber: Int, episodeCount: Int) -> MediaKind {
let t = typeName
if t.contains("综艺") || t.contains("真人秀") { return.variety}
if t.contains("纪录") { return.doc}
if t.contains("动漫") || t.contains("动画") || t.contains("番剧") || t.contains("国创") { return.anime}
if t.contains("电影") { return.movie}
if t.contains("电视剧") || t.contains("连续剧") || t.contains("网剧")
|| t.contains("短剧") || t.contains("剧集") { return.tv}
let ep = episodeTitle.trimmingCharacters(in:.whitespaces)
if episodeCount > 1 || episodeNumber > 1 { return.tv}
if ["正片", "HD", "高清", "完整版", "超清", "蓝光"].contains(where: { ep == $0})
|| ep.isEmpty {
return episodeCount <= 1 ? .movie : .unknown
}
return.unknown
}

/// 用户弹幕源（弹弹play 等）也要同一个集号：日期集名不能抠成 20240101
static func danmakuEpisodeNumber(_ episode: String) -> Int {
let label = episodeLabel(episode)
return [label.number, label.issue].compactMap { $0}.first(where: { $0 > 0}) ?? 1
}

// MARK: matcher 移植（PandaTv src/main/danmu/matcher.ts，MIT）

private static let chineseDigits: [Character: Int] = [
"零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6,
"七": 7, "八": 8, "九": 9, "壹": 1, "貳": 2, "參": 3, "肆": 4, "伍": 5,
"陸": 6, "柒": 7, "捌": 8, "玖": 9,
]
private static let chineseUnits: [Character: Int] = [
"十": 10, "百": 100, "千": 1000, "拾": 10, "佰": 100, "仟": 1000,
]

static func convertChineseNumber(_ raw: String) -> Int {
if !raw.isEmpty && raw.allSatisfy({ $0.isNumber}) { return Int(raw) ?? 0}
var result = 0
var current = 0
var lastUnit = 1
for char in raw {
if let digit = chineseDigits[char] {
current = digit
} else if let unit = chineseUnits[char] {
if current == 0 { current = 1}
if unit >= lastUnit { result = current * unit} else { result += current * unit}
lastUnit = unit
current = 0
}
}
if current > 0 { result += current}
return result
}

static func sanitizeSearchKeyword(_ str: String) -> String {
str.unicodeScalars
.filter {!((0x200B...0x200F).contains($0.value) || $0.value == 0xFEFF)}
.map { Character($0)}
.reduce(into: "") { $0.append($1)}
.trimmingCharacters(in:.whitespacesAndNewlines)
}

/// 标题归一化：NFKC 后只留中日韩文字与字母数字并小写（去标点/空格/符号）
static func stripNonTitleChars(_ str: String) -> String {
if str.isEmpty { return ""}
var normalized = str.applyingTransform(StringTransform(rawValue: "Any-NFKC"),
reverse: false) ?? str
normalized = normalized.applyingTransform(
StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? normalized
var out = ""
for scalar in normalized.unicodeScalars {
let v = scalar.value
let keep = (0x4E00...0x9FA5).contains(v) || (0x3400...0x4DBF).contains(v)
|| (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v)
|| (0x61...0x7A).contains(v) || (0x41...0x5A).contains(v)
|| (0x30...0x39).contains(v)
if keep { out.unicodeScalars.append(scalar)}
}
return out.lowercased()
}

/// 显式季数：第X季/期/部、Season X、Sx、Part X（中文数字可）
static func explicitSeasonNumber(_ text: String) -> Int? {
if text.isEmpty { return nil}
guard let groups = regexGroups(
#"(?:第\s*([0-9一二两三四五六七八九十百千万]+)\s*[季期部])|(?:S(?:eason)?\s*(\d+))|(?:Part\s*(\d+))"#,
in: text, caseInsensitive: true) else { return nil}
guard let token = groups[1] ?? groups[2] ?? groups[3] else { return nil}
let num = convertChineseNumber(token)
return num > 0 ? num : nil
}

static func stripSeasonSuffix(_ text: String) -> String {
regexReplace(#"(?:season|s|第)\s*[0-9一二两三四五六七八九十]+\s*(?:季|期|部(?!分))?"#,
in: text, template: "", caseInsensitive: true)
.trimmingCharacters(in:.whitespaces)
}

/// 集号解析：纯数字 / 第X集·话·回·期 / EPx·Ex / 尾部 _NN。
/// 比 PandaTv 多认中文数字（第十二集），CMS 集名常见，平台集名也不吃亏。
static func extractEpisodeNumber(fromTitle title: String) -> Int? {
let clean = title.trimmingCharacters(in:.whitespaces)
if clean.isEmpty { return nil}
if let groups = regexGroups(#"^(\d{1,4})$"#, in: clean),
let text = groups[1] { return Int(text)}
if let groups = regexGroups(#"第\s*0*(\d{1,4})\s*[集话回期]"#, in: clean),
let text = groups[1] { return Int(text)}
if let groups = regexGroups(#"第\s*([零一二两三四五六七八九十百千]+)\s*[集话回期]"#, in: clean),
let text = groups[1] {
let num = convertChineseNumber(text)
if num > 0 { return num}
}
if let groups = regexGroups(#"(?:^|\b)(?:EP|E)\s*0*(\d{1,4})(?:\b|$)"#,
in: clean, caseInsensitive: true),
let text = groups[1] { return Int(text)}
if let groups = regexGroups(#"_0*(\d{1,4})$"#, in: clean),
let text = groups[1] { return Int(text)}
return nil
}

/// 标题匹配：归一化后包含，或有序字符相似度 ≥0.8；带季数时季数必须对得上
static func titleMatches(title: String, query: String,
parsedSeason: Int? = nil, threshold: Double = 0.8) -> Bool {
if title.isEmpty || query.isEmpty { return false}
let t = stripNonTitleChars(title)
let q = stripNonTitleChars(query)
if t.isEmpty || q.isEmpty { return false}
let querySeason = parsedSeason ?? explicitSeasonNumber(query)
if let querySeason = querySeason, let titleSeason = explicitSeasonNumber(title) {
if querySeason > 1 && titleSeason != querySeason { return false}
if querySeason == 1 && titleSeason != 1 { return false}
}
var qList = [q]
if querySeason != nil && parsedSeason == nil {
let stripped = stripNonTitleChars(stripSeasonSuffix(query))
if !stripped.isEmpty && stripped != q { qList.append(stripped)}
}
if qList.contains(where: { t.contains($0) || $0.contains(t)}) { return true}
let tChars = Array(t)
return qList.contains { kw in
let kwChars = Array(kw)
if abs(tChars.count - kwChars.count) > Int(Double(max(tChars.count, kwChars.count)) * 0.7)
|| kw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber)}) {
return false
}
var matched = 0
var idx = 0
for ch in kwChars {
if idx < tChars.count, let found = tChars[idx...].firstIndex(of: ch) {
matched += 1
idx = found + 1
}
}
return Double(matched) / Double(kwChars.count) >= threshold
}
}

/// 电影标题只去掉版别词（剧场版/国语版等），副标题与续集序号保留：
/// 系列名前缀是弱标识，不能靠包含关系认电影
private static func movieTitle(_ value: String) -> String {
var t = stripNonTitleChars(value)
t = regexReplace(#"剧场版|劇場版|电影版|電影版"#, in: t, template: "")
t = regexReplace(#"(?:普通话|普通話|国语|國語|日语|日語|原声|原聲|粤语|粵語|英语|英語)(?:配音)?版?$"#,
in: t, template: "")
return t
}

private static func movieScore(candidate: Candidate, title: String) -> Int {
if let type = candidate.type,
regexContains(#"电视剧|剧集|综艺|连续剧"#, in: type) { return -1}
// 电影合集里预告/花絮也计数，集数>1 又不是电影类型的基本是剧集
if (candidate.episodeCount ?? 0) > 1 && !(candidate.type?.contains("电影") ?? false) {
return -1
}
let main = movieTitle(title)
let actual = movieTitle(candidate.title)
if main.isEmpty || actual.isEmpty { return -1}
if actual == main { return 100}
if main.hasPrefix(actual) || actual.hasPrefix(main) { return -1}
if candidate.aliases.contains(where: { movieTitle($0) == main}) { return 90}
return -1
}

/// 候选打分（PandaTv scoreCandidate）：标题 100/75/55/45，季数 ±，
/// 年份同年 +30/差一年 +10/差得越多扣越多，类型对上 +20、电影与剧集互斥 -35。
/// 返回 -1 表示不是同一部片。
static func scoreCandidate(candidate: Candidate, query: Query) -> Int {
let normCand = stripNonTitleChars(candidate.title)
let normQuery = stripNonTitleChars(query.title)
if normCand.isEmpty || normQuery.isEmpty { return -1}
var score = 0
if query.kind == .movie {
score = movieScore(candidate: candidate, title: query.title)
if score < 0 { return -1}
} else if normCand == normQuery {
score += 100
} else if normCand.hasPrefix(normQuery) || normQuery.hasPrefix(normCand) {
score += 75
} else if titleMatches(title: candidate.title, query: query.title) {
score += 55
} else if candidate.aliases.contains(where: { titleMatches(title: $0, query: query.title)}) {
score += 45
} else {
return -1
}
let querySeason = explicitSeasonNumber(query.title)
let candSeason = explicitSeasonNumber(candidate.title)
if let querySeason = querySeason {
if candSeason == querySeason {
score += 25
} else if querySeason == 1 && candSeason == nil {
score += 15
} else if let candSeason = candSeason, candSeason != querySeason {
if query.kind == .variety { return -1}
score -= 60
}
} else if let candSeason = candSeason, candSeason > 1 {
score -= 20
}
if let year = query.year, let candYear = candidate.year {
let diff = abs(year - candYear)
if diff == 0 { score += 30}
else if diff == 1 { score += 10}
else { score -= min(40, diff * 10)}
}
if let wantedType = query.kind.chineseName, let candType = candidate.type {
if candType.contains(wantedType) {
score += 20
} else if query.kind == .movie && !candType.contains("动漫") {
score -= 35
} else if query.kind != .movie && candType.contains("电影") {
score -= 35
}
}
return score
}

/// 综艺集名拼全：短标签带日期、长标题才带上/下与版别，几段拼起来再解析
static func varietyEpisodeTitle(_ fields: [String]) -> String {
var seen = Set<String>()
return fields
.map { $0.trimmingCharacters(in:.whitespaces)}
.filter {!$0.isEmpty && seen.insert($0).inserted}
.joined(separator: " ")
}

    /// 集名标签解析（PandaTv issueLabel）：日期统一成 yyyyMMdd，认期数
    /// （阿拉伯/中文数字）、版别（先导/加更/花絮…）与上中下。
    /// 上中下要求有边界，避免「第2期：下乡体验」被误读成下集。
    static func episodeLabel(_ title: String) -> EpisodeLabel {
        var text = sanitizeSearchKeyword(title)
        text = text.applyingTransform(StringTransform(rawValue: "Any-NFKC"), reverse: false) ?? text
        if let groups = regexGroups(#"(20\d{2})[-./年](\d{1,2})[-./月](\d{1,2})日?"#, in: text),
           let y = groups[1], let m = groups[2], let d = groups[3],
           let range = regexRange(#"(20\d{2})[-./年](\d{1,2})[-./月](\d{1,2})日?"#, in: text) {
            let compact = y + String(repeating: "0", count: max(0, 2 - m.count)) + m
                + String(repeating: "0", count: max(0, 2 - d.count)) + d
            text.replaceSubrange(range, with: compact)
        }
        var label = EpisodeLabel()
        label.date = regexGroups(#"(?:^|\D)(20\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01]))(?!\d)"#,
                                 in: text)?[1] ?? nil
        if let issueText = regexGroups(#"(?:^|\D)(\d{1,4}|[零一二两三四五六七八九十百]+)\s*期"#,
                                       in: text)?[1] ?? nil {
            label.issue = convertChineseNumber(issueText)
        }
        label.edition = regexGroups(
            #"(先导|加更|预告|花絮|纯享|番外|特辑|特别篇|彩蛋|抢先|衍生|幕后|未播|加长|会员专享|精编|速看)"#,
            in: text)?[1] ?? nil
        label.part = regexGroups(#"[(（【\[]\s*([上中下])(?:半[场集部]|篇|集|部)?\s*[)）】\]]"#,
                                 in: text)?[1] ?? nil
        if label.part == nil {
            label.part = regexGroups(
                #"(?:^|期|集|先导片?|加更版?|20\d{6})[\s·:_.-]*([上中下])(?=$|[\s:·,。!_.(（【\[-]|半[场集部]|篇|集|部|加更)"#,
                in: text)?[1] ?? nil
        }
        label.number = extractEpisodeNumber(fromTitle: text)
        label.normalizedTitle = stripNonTitleChars(text)
        return label
    }

    /// 综艺对集（PandaTv matchIssue）：平台序号常把先导/加更/上下集都数进去，
    /// 先认期数标签；只有集名是纯计数（第3集）且平台没有期数时才按序号对，
    /// 混合列表里序号不可信就宁可不对（换下一个候选/平台）也不猜错集。
    private static func matchIssue(links: [EpisodeLink], episode: Int,
                                   wanted: EpisodeLabel) -> EpisodeLink? {
        let counter = regexGroups(#"^(?:第|ep?)?(\d{1,4})集?$"#, in: wanted.normalizedTitle)?[1] ?? nil
        let number: Int? = wanted.normalizedTitle.isEmpty ? episode
            : (counter.flatMap { Int($0) } ?? wanted.issue)
        let candidates = links.map { (link: $0, label: episodeLabel($0.title)) }
        let wholeIssue = number != nil && wanted.date == nil
            && wanted.part == nil && wanted.edition == nil
        if wholeIssue, let number = number,
           !candidates.contains(where: { $0.label.issue != nil }) {
            let main = candidates.filter { $0.label.edition == nil && $0.label.part == nil }
            let explicit = main.filter { extractEpisodeNumber(fromTitle: $0.link.title) == number }
            if !explicit.isEmpty {
                return explicit.count == 1 ? explicit[0].link : nil
            }
            if main.count != links.count
                || main.contains(where: { extractEpisodeNumber(fromTitle: $0.link.title) != nil }) {
                return nil
            }
            let numbered = main.filter { $0.link.number == number }
            if !numbered.isEmpty {
                return numbered.count == 1 ? numbered[0].link : nil
            }
            return links.allSatisfy { $0.number == nil }
                ? (links.indices.contains(number - 1) ? links[number - 1] : nil) : nil
        }
        var best: EpisodeLink?
        var bestScore = 0
        for (link, label) in candidates {
            if wanted.part != label.part || wanted.edition != label.edition { continue }
            if let wantedDate = wanted.date, let date = label.date, wantedDate != date { continue }
            if let number = number, let issue = label.issue, number != issue { continue }
            // 精确集名 > 日期+期数 > 单一标识；并列最高分不猜，换下一个候选
            let sameDate = wanted.date != nil && wanted.date == label.date
            let sameIssue = number != nil && number == label.issue
            let exact = !wanted.normalizedTitle.isEmpty
                && wanted.normalizedTitle == label.normalizedTitle
            let named = wanted.date == nil && number == nil
                && wanted.normalizedTitle.count >= 3
                && label.normalizedTitle.contains(wanted.normalizedTitle)
            let score = exact ? 4 : (sameDate ? 2 : 0) + ((sameIssue || named) ? 1 : 0)
            if score > bestScore {
                bestScore = score
                best = link
            } else if score == bestScore && best?.id != link.id {
                best = nil
            }
        }
        return best
    }

    /// 电影对集（PandaTv movieFeature）：剔掉预告/花絮等，只剩一条正片才认；
    /// 多条带集号的是剧集不是电影，宁可不对。
    private static func movieFeature(links: [EpisodeLink]) -> EpisodeLink? {
        let features = links.filter {
            !regexContains(#"预告片?|花絮|特辑|片花|幕后制作|彩蛋|片段|非正片|\b(?:trailer|teaser)\b"#,
                           in: $0.title, caseInsensitive: true)
        }
        if features.count == 1 { return features[0] }
        if features.contains(where: { extractEpisodeNumber(fromTitle: $0.title) != nil }) {
            return nil
        }
        let main = features.filter { $0.title.contains("正片") }
        return main.count == 1 ? main[0] : nil
    }

    /// 选集（PandaTv pickEpisodeLink）：电影认正片；综艺或集名带期数/日期
    /// 走 matchIssue；其余依次按日期、集名、平台集号、标题集号、位置对。
    /// 比 PandaTv 多一道上中下/版别守卫：剧集「第1集下」不能对到「第1集上」，
    /// 加更/花絮集不能拿正片弹幕顶替，平台没有对应版别就返回 nil。
    static func pickEpisode(links: [EpisodeLink], query: Query,
                            candidateType: String?) -> EpisodeLink? {
        if links.isEmpty { return nil }
        if query.kind == .movie { return movieFeature(links: links) }
        let wanted = episodeLabel(query.episodeTitle)
        let isVariety: Bool? = query.kind == .variety ? true
            : (query.kind == .unknown ? (candidateType?.contains("综艺") ?? false) : false)
        if isVariety != false {
            if isVariety == true || wanted.issue != nil || wanted.date != nil {
                return matchIssue(links: links, episode: query.episode, wanted: wanted)
            }
        }
        var pool = links
        var positionalAllowed = true
        if wanted.part != nil || wanted.edition != nil {
            let matching = links.filter {
                let label = episodeLabel($0.title)
                return label.part == wanted.part && label.edition == wanted.edition
            }
            if matching.isEmpty { return nil }
            if wanted.number == nil && wanted.date == nil {
                // 只有「上集/下集/加更」这类集名：集号是目录位置，
                // 先看同位置那条版别对不对，再看是否唯一
                if links.indices.contains(query.episode - 1) {
                    let atPosition = links[query.episode - 1]
                    let label = episodeLabel(atPosition.title)
                    if label.part == wanted.part && label.edition == wanted.edition {
                        return atPosition
                    }
                }
                return matching.count == 1 ? matching[0] : nil
            }
            pool = matching
            positionalAllowed = false
        }
        if query.episode == 1 && pool.count == 1 { return pool[0] }
        if !query.episodeTitle.isEmpty {
            if let date = wanted.date {
                if let byDate = pool.first(where: {
                    $0.title.replacingOccurrences(of: "-", with: "")
                        .replacingOccurrences(of: ".", with: "")
                        .replacingOccurrences(of: "/", with: "")
                        .contains(date)
                }) { return byDate }
            }
            let cleanTarget = wanted.normalizedTitle
            if cleanTarget.count >= 3,
               let byTitle = pool.first(where: {
                   let norm = stripNonTitleChars($0.title)
                   return norm == cleanTarget || norm.contains(cleanTarget)
                       || cleanTarget.contains(norm)
               }) { return byTitle }
        }
        if let byNumber = pool.first(where: { $0.number == query.episode }) {
            return byNumber
        }
        if let byParsed = pool.first(where: {
            extractEpisodeNumber(fromTitle: $0.title) == query.episode
        }) { return byParsed }
        if positionalAllowed && pool.indices.contains(query.episode - 1) {
            return pool[query.episode - 1]
        }
        return nil
    }

    // MARK: 通用工具

    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    /// 正则首个匹配的分组（[0]=整段，未参与的组为 nil）；无匹配返回 nil
    static func regexGroups(_ pattern: String, in text: String,
                            caseInsensitive: Bool = false) -> [String?]? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let ns = text as NSString
        return (0..<match.numberOfRanges).map { i in
            let range = match.range(at: i)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
    }

    private static func regexRange(_ pattern: String, in text: String) -> Range<String.Index>? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return Range(match.range, in: text)
    }

    private static func regexContains(_ pattern: String, in text: String,
                                      caseInsensitive: Bool = false) -> Bool {
        regexGroups(pattern, in: text, caseInsensitive: caseInsensitive) != nil
    }

    private static func regexReplace(_ pattern: String, in text: String,
                                     template: String,
                                     caseInsensitive: Bool = false) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []) else {
            return text
        }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// 各平台类型字符串统一成 电影/电视剧/动漫/综艺/纪录片（sources/*.ts 的 map*Type）
    private static func mapCandidateType(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("电影") || lower.contains("movie") { return "电影" }
        if lower.contains("番剧") || lower.contains("国创") || lower.contains("动漫")
            || lower.contains("动画") || lower.contains("anime") { return "动漫" }
        if lower.contains("纪录片") || lower.contains("documentary") { return "纪录片" }
        if lower.contains("综艺") || lower.contains("真人秀") || lower.contains("variety") {
            return "综艺"
        }
        return "电视剧"
    }

    private static func yearInText(_ text: String) -> Int? {
        guard let groups = regexGroups(#"([12][890]\d\d)"#, in: text),
              let value = groups[1] else { return nil }
        return Int(value)
    }

    private static func stripTags(_ s: String) -> String {
        var out = s
        while let lt = out.firstIndex(of: "<"), let gt = out[lt...].firstIndex(of: ">") {
            out.removeSubrange(lt...gt)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func md5Hex(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private static func request(_ urlString: String, headers: [String: String] = [:],
                                body: Data? = nil, method: String? = nil,
                                timeout: TimeInterval = 10) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body = body {
            req.httpBody = body
            req.httpMethod = method ?? "POST"
        } else if let method = method {
            req.httpMethod = method
        }
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode < 400 else { return nil }
        return data
    }

    private static func getJSON(_ urlString: String, headers: [String: String] = [:],
                                body: Data? = nil, timeout: TimeInterval = 10) async -> [String: Any]? {
        guard let data = await request(urlString, headers: headers, body: body, timeout: timeout),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// 并行拉多个分段 URL，返回各自 Data（失败的跳过）
    private static func fetchSegments(_ urls: [String], headers: [String: String] = [:]) async -> [Data] {
        var results: [Data] = []
        await withTaskGroup(of: Data?.self) { group in
            for url in urls {
                group.addTask { await PlatformDanmakuService.request(url, headers: headers, timeout: 10) }
            }
            for await data in group {
                if let data = data { results.append(data) }
            }
        }
        return results
    }

    private static func parseColor(_ value: Any?) -> UInt32 {
        if let n = value as? NSNumber {
            let v = n.int64Value
            if v >= 0 && v <= 0xFFFFFF { return UInt32(v) }
            return 0xFFFFFF
        }
        let s = stringValue(value).trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return 0xFFFFFF }
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            if hex.count == 6, let v = UInt32(hex, radix: 16) { return v }
            if hex.count == 8, let v = UInt32(String(hex.dropFirst(2)), radix: 16) { return v }
            return 0xFFFFFF
        }
        if s.count == 6, let v = UInt32(s, radix: 16), s.allSatisfy({ $0.isHexDigit }) { return v }
        if let v = UInt32(s), v <= 0xFFFFFF { return v }
        return 0xFFFFFF
    }

    private static func timeToSeconds(_ raw: String) -> Double {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: ":").map { Double($0) ?? -1 }
        if parts.contains(where: { $0 < 0 }) || parts.isEmpty { return 0 }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return parts[0]
    }

    // MARK: 芒果TV（sources/mango.ts）

    private static func searchMango(keyword: String) async -> [Candidate] {
        // abroad=0 国内版优先；海外/VPN 节点下国内搜索常不返回 mediaRebirthV2
        // 正片块（只剩相关视频块），这时从相关视频的 clipId 兜底合集，
        // 再不行试 abroad=1 国际版（标题繁体，靠 stripNonTitleChars 繁转简匹配）
        for abroad in [0, 1] {
            let hour = Int(Date().timeIntervalSince1970 / 3600)
            let did = md5Hex("panda-danmu-mango-\(hour)")
            let seq = md5Hex("\(did).\(Int(Date().timeIntervalSince1970 * 1000))")
            let searchURL = "https://mobileso.bz.mgtv.com/aphone/search/rebirth/v2?q=\(enc(keyword))&_support=10100001&device=23127PN0CC&osVersion=16&appVersion=9.3.3&did=\(did)&mac=\(did)&seqId=\(seq)&ticket=&userId=0&osType=android&type=10&abroad=\(abroad)"
            guard let obj = await getJSON(searchURL, headers: ["User-Agent": "Dalvik/2.1.0 (Linux; U; Android 16; 23127PN0CC Build/AP1A.240505.003)"]),
                  let data = obj["data"] as? [String: Any],
                  let contents = data["contents"] as? [[String: Any]] else { continue }
            var results: [Candidate] = []
            var seen = Set<String>()
            for block in contents where stringValue(block["type"]) == "mediaRebirthV2" {
                for item in block["data"] as? [[String: Any]] ?? [] {
                    let source = stringValue(item["source"])
                    if !source.isEmpty && source != "imgo" { continue }
                    let clipId = stringValue(item["clipId"])
                    let name = stripTags(stringValue(item["title"]))
                        .replacingOccurrences(of: ":", with: "：")
                    if clipId.isEmpty || name.isEmpty || seen.contains(clipId) { continue }
                    seen.insert(clipId)
                    let descText: String
                    if let desc = item["desc"] as? [Any] {
                        descText = desc.first.map { stringValue($0) } ?? ""
                    } else {
                        descText = stringValue(item["desc"])
                    }
                    let typeStr = descText.split(separator: "/").first.map(String.init) ?? ""
                    let count = Int(stringValue(item["videoCount"])) ?? 0
                    results.append(Candidate(
                        mediaId: clipId, title: name,
                        year: yearInText(descText),
                        type: mapCandidateType(typeStr.replacingOccurrences(of: "类型:", with: "")
                            .replacingOccurrences(of: "类型：", with: "")
                            .replacingOccurrences(of: "類型:", with: "")
                            .replacingOccurrences(of: "類型：", with: "")),
                        episodeCount: count > 0 ? count : nil))
                }
            }
            if !results.isEmpty { return results }
            // 无正片块：相关视频块的 clipId 就是正片合集 id，
            // 标题带片名的出现次数最多的 clipId 最可信
            var clipCounts: [String: Int] = [:]
            for block in contents {
                for item in block["data"] as? [[String: Any]] ?? [] {
                    let clipId = stringValue(item["clipId"])
                    let name = stripTags(stringValue(item["title"]))
                    if clipId.isEmpty || !name.contains(keyword) { continue }
                    clipCounts[clipId, default: 0] += 1
                }
            }
            let fallback = clipCounts.sorted { $0.value > $1.value }.prefix(2)
                .map { Candidate(mediaId: $0.key, title: keyword) }
            if !fallback.isEmpty { return fallback }
        }
        return []
    }

    private static func mangoEpisodes(candidate: Candidate) async -> [EpisodeLink] {
        let cid = candidate.mediaId
        func fetchMonth(_ month: String) async -> [String: Any]? {
            let url = "https://pcweb.api.mgtv.com/variety/showlist?allowedRC=1&collection_id=\(cid)&month=\(month)&page=1&_support=10000000"
            let obj = await getJSON(url, headers: ["Referer": "https://www.mgtv.com/"])
            return obj?["data"] as? [String: Any]
        }
        guard let first = await fetchMonth(""),
              let firstList = first["list"] as? [[String: Any]], !firstList.isEmpty else { return [] }
        if candidate.type == "电影" {
            let main = firstList.first { stringValue($0["isIntact"]) == "1" }
                ?? firstList.first { stringValue($0["isnew"]) != "2" }
                ?? firstList.first
            guard let main = main, !stringValue(main["video_id"]).isEmpty else { return [] }
            let title = stringValue(main["t3"]).isEmpty
                ? stringValue(main["t1"]) : stringValue(main["t3"])
            return [EpisodeLink(number: 1, title: title.isEmpty ? "正片" : title,
                                id: stringValue(main["video_id"]),
                                duration: timeToSeconds(stringValue(main["time"])))]
        }
        // 只留本合集的条目（src_clip_id 指向别的合集的是混入的推荐）
        func ownItems(_ list: [[String: Any]]) -> [[String: Any]] {
            list.filter {
                let src = stringValue($0["src_clip_id"])
                return src.isEmpty || src == cid
            }
        }
        var episodes = ownItems(firstList)
        let months = (first["tab_m"] as? [[String: Any]] ?? []).dropFirst().prefix(5)
            .map { stringValue($0["m"]) }.filter { !$0.isEmpty }
        for month in months {
            if let page = await fetchMonth(month), let list = page["list"] as? [[String: Any]] {
                episodes.append(contentsOf: ownItems(list))
            }
        }
        // 芒果的非正片黑名单（PandaTv MANGO_BLACKLIST）：综艺的先导/加更也剔，
        // 与 matchIssue 的版别守卫叠加——CMS 那集若是加更，芒果这边宁可无弹幕
        let blacklist = #"抢先(看|版)|加更(版)?|花絮|预告|特辑|(特别|惊喜|纳凉)?企划|彩蛋|专访|幕后(花絮)?|直播|纯享|未播|衍生|番外|会员(专享|加长)|片花|精华|看点|速看|解读|reaction|超前营业|超前(vlog)?|陪看(记)?|影评"#
        var seenVid = Set<String>()
        var links: [EpisodeLink] = []
        for item in episodes {
            let vid = stringValue(item["video_id"])
            if vid.isEmpty || seenVid.contains(vid) || stringValue(item["isnew"]) == "2" { continue }
            let fullTitle = candidate.type == "综艺"
                ? varietyEpisodeTitle([stringValue(item["t2"]), stringValue(item["t1"]),
                                       stringValue(item["t3"])])
                : "\(stringValue(item["t2"])) \(stringValue(item["t1"]))"
                    .trimmingCharacters(in: .whitespaces)
            if regexContains(blacklist, in: fullTitle, caseInsensitive: true) { continue }
            seenVid.insert(vid)
            links.append(EpisodeLink(
                number: extractEpisodeNumber(fromTitle: fullTitle) ?? (links.count + 1),
                title: fullTitle.isEmpty ? "第\(links.count + 1)集" : fullTitle,
                id: vid,
                duration: timeToSeconds(stringValue(item["time"]))))
        }
        return links
    }

    private static func mangoComments(candidate: Candidate, link: EpisodeLink) async -> [DanmakuItem] {
        let cid = candidate.mediaId
        var duration = link.duration
        if duration <= 0 {
            if let info = await getJSON("https://pcweb.api.mgtv.com/video/info?cid=\(cid)&vid=\(link.id)"),
               let d = info["data"] as? [String: Any], let i = d["info"] as? [String: Any] {
                duration = timeToSeconds(stringValue(i["time"]))
            }
        }
        if duration <= 0 { duration = 3600 }
        var cdnHost = ""
        var cdnVersion = ""
        if let ctl = await getJSON("https://galaxy.bz.mgtv.com/getctlbarrage?version=8.1.39&abroad=0&uuid=&os=10.15.7&platform=0&mac=&vid=\(link.id)&pid=&cid=\(cid)&ticket="),
           let d = ctl["data"] as? [String: Any] {
            cdnHost = stringValue(d["cdn_list"]).split(separator: ",").first.map(String.init) ?? ""
            cdnVersion = stringValue(d["cdn_version"])
        }
        let segmentCount = min(90, Int(ceil(duration / 60)))
        var urls: [String] = []
        for i in 0..<segmentCount {
            if !cdnHost.isEmpty && !cdnVersion.isEmpty {
                urls.append("https://\(cdnHost)/\(cdnVersion)/\(i).json")
            } else {
                urls.append("https://galaxy.bz.mgtv.com/rdbarrage?vid=\(link.id)&cid=\(cid)&time=\(i * 60000)")
            }
        }
        var items: [DanmakuItem] = []
        for data in await fetchSegments(urls) {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = obj["data"] as? [String: Any],
                  let list = d["items"] as? [[String: Any]] else { continue }
            for raw in list {
                let text = stringValue(raw["content"]).trimmingCharacters(in: .whitespaces)
                let time = (Double(stringValue(raw["time"])) ?? -1) / 1000
                if text.isEmpty || time < 0 { continue }
                var mode = 1
                let pos = Int(stringValue(raw["v2_position"])) ?? 0
                if pos == 1 { mode = 5 } else if pos == 2 { mode = 4 }
                var color: UInt32 = 0xFFFFFF
                if let v2 = raw["v2_color"] as? [String: Any],
                   let left = v2["color_left"] as? [String: Any] {
                    let r = Int(stringValue(left["r"])) ?? -1
                    let g = Int(stringValue(left["g"])) ?? -1
                    let b = Int(stringValue(left["b"])) ?? -1
                    if r >= 0 && g >= 0 && b >= 0 {
                        color = UInt32((min(255, r) << 16) | (min(255, g) << 8) | min(255, b))
                    }
                }
                items.append(DanmakuItem(time: time, text: text, color: color, mode: mode))
            }
        }
        return items
    }

    // MARK: B站（sources/bilibili.ts）

    private static func searchBilibili(keyword: String) async -> [Candidate] {
        var mixinKey = "dba4a5925b345b4598b7452c75070bca"
        if let nav = await getJSON("https://api.bilibili.com/x/web-interface/nav", headers: ["Referer": "https://www.bilibili.com/"]),
           let d = nav["data"] as? [String: Any], let wbi = d["wbi_img"] as? [String: Any] {
            let img = stringValue(wbi["img_url"]).split(separator: "/").last.map(String.init) ?? ""
            let sub = stringValue(wbi["sub_url"]).split(separator: "/").last.map(String.init) ?? ""
            let raw = String(img.split(separator: ".").first ?? "") + String(sub.split(separator: ".").first ?? "")
            let table = [46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,14,39,12,38,41,13,37,48,7,16,24,55,40,61,26,17,0,1,60,51,30,4,22,25,54,21,56,59,6,63,57,62,11,36,20,34,44,52]
            let chars = Array(raw)
            if chars.count >= 64 {
                mixinKey = String(table.map { chars[$0] }.prefix(32))
            }
        }
        func signedQuery(_ params: [String: String]) -> String {
            var p = params
            p["wts"] = String(Int(Date().timeIntervalSince1970))
            let query = p.keys.sorted().map { "\(enc($0))=\(enc(p[$0] ?? ""))" }.joined(separator: "&")
            return query + "&w_rid=" + md5Hex(query + mixinKey)
        }
        var results: [Candidate] = []
        var seen = Set<String>()
        for type in ["media_bangumi", "media_ft"] {
            let qs = signedQuery(["keyword": keyword, "search_type": type])
            guard let obj = await getJSON("https://api.bilibili.com/x/web-interface/wbi/search/type?\(qs)",
                                          headers: ["Referer": "https://www.bilibili.com/"]),
                  let d = obj["data"] as? [String: Any],
                  let result = d["result"] as? [[String: Any]] else { continue }
            for item in result {
                let seasonId = stringValue(item["season_id"])
                let bvid = stringValue(item["bvid"])
                let mediaId = !seasonId.isEmpty ? "ss\(seasonId)"
                    : (!bvid.isEmpty ? "bv\(bvid)" : "")
                let name = stripTags(stringValue(item["title"]))
                    .replacingOccurrences(of: ":", with: "：")
                if mediaId.isEmpty || name.isEmpty || seen.contains(mediaId) { continue }
                seen.insert(mediaId)
                var year: Int?
                let pubtime = Double(stringValue(item["pubtime"])) ?? 0
                let pubdate = stringValue(item["pubdate"])
                if pubtime > 0 {
                    year = Calendar.current.component(
                        .year, from: Date(timeIntervalSince1970: pubtime))
                } else if let stamp = Double(pubdate), stamp > 0, pubdate.count > 4 {
                    year = Calendar.current.component(
                        .year, from: Date(timeIntervalSince1970: stamp))
                } else {
                    year = parseYear(pubdate)
                }
                let mediaType = mapCandidateType(stringValue(item["season_type_name"]))
                let orgTitle = stripTags(stringValue(item["org_title"]))
                let epSize = Int(stringValue(item["ep_size"])) ?? 0
                results.append(Candidate(
                    mediaId: mediaId, title: name, year: year, type: mediaType,
                    episodeCount: mediaType == "电影" ? 1 : (epSize > 0 ? epSize : nil),
                    aliases: (!orgTitle.isEmpty && orgTitle != name) ? [orgTitle] : []))
            }
        }
        return results
    }

    private static func bilibiliEpisodes(candidate: Candidate) async -> [EpisodeLink] {
        if candidate.mediaId.hasPrefix("ss") {
            let seasonId = String(candidate.mediaId.dropFirst(2))
            for api in ["https://api.bilibili.com/pgc/view/web/season?season_id=\(seasonId)",
                        "https://api.bilibili.com/pgc/web/season/section?season_id=\(seasonId)"] {
                guard let obj = await getJSON(api, headers: ["Referer": "https://www.bilibili.com/"]),
                      let result = obj["result"] as? [String: Any] else { continue }
                var rawEps: [[String: Any]] = []
                if let main = result["main_section"] as? [String: Any],
                   let eps = main["episodes"] as? [[String: Any]] {
                    rawEps = eps
                } else if let eps = result["episodes"] as? [[String: Any]] {
                    rawEps = eps
                }
                let usable = rawEps.filter {
                    !stringValue($0["id"]).isEmpty && !stringValue($0["cid"]).isEmpty
                }
                if usable.isEmpty { continue }
                return usable.enumerated().map { idx, item in
                    let rawTitle = stringValue(item["title"])
                    let label: String
                    let showTitle = stringValue(item["show_title"])
                    if !showTitle.isEmpty {
                        label = showTitle
                    } else {
                        let head = (!rawTitle.isEmpty
                            && rawTitle.allSatisfy({ $0.isNumber }))
                            ? "第\(rawTitle)话"
                            : (rawTitle.isEmpty ? "第\(idx + 1)话" : rawTitle)
                        label = "\(head) \(stringValue(item["long_title"]))"
                            .trimmingCharacters(in: .whitespaces)
                    }
                    return EpisodeLink(
                        number: extractEpisodeNumber(fromTitle: rawTitle.isEmpty ? label : rawTitle)
                            ?? (idx + 1),
                        title: label,
                        id: "\(stringValue(item["cid"]))|\(stringValue(item["aid"]))",
                        duration: (Double(stringValue(item["duration"])) ?? 0) / 1000)
                }
            }
            return []
        }
        if candidate.mediaId.hasPrefix("bv") {
            // UGC 多 P（电影/综艺常以投稿形式在 B站）
            let bvid = String(candidate.mediaId.dropFirst(2))
            guard let obj = await getJSON(
                    "https://api.bilibili.com/x/web-interface/view?bvid=\(enc(bvid))",
                    headers: ["Referer": "https://www.bilibili.com/"]),
                  let d = obj["data"] as? [String: Any],
                  let pages = d["pages"] as? [[String: Any]] else { return [] }
            let aid = stringValue(d["aid"])
            return pages.enumerated().compactMap { idx, page in
                let cid = stringValue(page["cid"])
                if cid.isEmpty { return nil }
                let pageNo = Int(stringValue(page["page"])) ?? (idx + 1)
                let part = stringValue(page["part"]).trimmingCharacters(in: .whitespaces)
                return EpisodeLink(
                    number: pageNo,
                    title: part.isEmpty ? "P\(pageNo)" : part,
                    id: "\(cid)|\(aid)",
                    duration: Double(stringValue(page["duration"])) ?? 0)
            }
        }
        return []
    }

    private static func bilibiliComments(link: EpisodeLink) async -> [DanmakuItem] {
        let parts = link.id.split(separator: "|", omittingEmptySubsequences: false)
        let cid = parts.first.map(String.init) ?? ""
        let aid = parts.count > 1 ? String(parts[1]) : ""
        guard !cid.isEmpty else { return [] }
        let segmentCount = link.duration > 0 ? min(25, Int(ceil(link.duration / 360))) : 12
        var urls: [String] = []
        for i in 1...segmentCount {
            if aid.isEmpty {
                urls.append("https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid=\(cid)&segment_index=\(i)")
            } else {
                urls.append("https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid=\(cid)&pid=\(aid)&segment_index=\(i)")
            }
        }
        var items: [DanmakuItem] = []
        for data in await fetchSegments(urls, headers: ["Referer": "https://www.bilibili.com/"]) {
            items.append(contentsOf: parseBilibiliProtobuf(data))
        }
        return items
    }

    /// B站 seg.so protobuf 最小解析：field1=弹幕消息，内含 2=时间ms 3=模式 5=颜色 7=文本
    private static func parseBilibiliProtobuf(_ data: Data) -> [DanmakuItem] {
        let bytes = [UInt8](data)
        var items: [DanmakuItem] = []
        var offset = 0
        while offset < bytes.count {
            guard let (key, afterKey) = readVarint(bytes, offset) else { break }
            offset = afterKey
            let field = key >> 3
            let wire = key & 7
            if field != 1 || wire != 2 {
                guard let next = skipField(bytes, offset, wire), next > offset else { break }
                offset = next
                continue
            }
            guard let (msg, nextOffset) = readLengthDelimited(bytes, offset) else { break }
            offset = nextOffset
            var inner = 0
            var progress: UInt64 = 0
            var mode = 1
            var color: UInt32 = 0xFFFFFF
            var content = ""
            while inner < msg.count {
                guard let (tag, afterTag) = readVarint(msg, inner) else { break }
                inner = afterTag
                let fn = tag >> 3
                let wt = tag & 7
                if wt == 0 {
                    guard let (val, next) = readVarint(msg, inner) else { break }
                    inner = next
                    if fn == 2 { progress = val }
                    else if fn == 3 { mode = Int(val) }
                    else if fn == 5 { color = UInt32(val & 0xFFFFFF) }
                } else if wt == 2 {
                    guard let (valBytes, next) = readLengthDelimited(msg, inner) else { break }
                    inner = next
                    if fn == 7 { content = String(bytes: valBytes, encoding: .utf8) ?? "" }
                } else {
                    guard let next = skipField(msg, inner, wt), next > inner else { break }
                    inner = next
                }
            }
            if !content.isEmpty {
                let m = (mode == 4 || mode == 5) ? mode : 1
                items.append(DanmakuItem(time: Double(progress) / 1000, text: content, color: color, mode: m))
            }
        }
        return items
    }

    private static func readVarint(_ bytes: [UInt8], _ offset: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var pos = offset
        while pos < bytes.count && pos - offset < 10 {
            let b = bytes[pos]
            pos += 1
            if shift < 64 {
                result |= UInt64(b & 0x7F) << shift
            }
            if (b & 0x80) == 0 { return (result, pos) }
            shift += 7
        }
        return pos > offset ? (result, pos) : nil
    }

    private static func readLengthDelimited(_ bytes: [UInt8], _ offset: Int) -> ([UInt8], Int)? {
        guard let (length, start) = readVarint(bytes, offset) else { return nil }
        let end = min(bytes.count, start + Int(min(length, UInt64(bytes.count))))
        guard end >= start else { return nil }
        return (Array(bytes[start..<end]), end)
    }

    private static func skipField(_ bytes: [UInt8], _ offset: Int, _ wire: UInt64) -> Int? {
        switch wire {
        case 0: return readVarint(bytes, offset)?.1
        case 1: return offset + 8
        case 2: return readLengthDelimited(bytes, offset)?.1
        case 5: return offset + 4
        default: return nil
        }
    }

    // MARK: 腾讯视频（sources/tencent.ts）

    private static func searchTencent(keyword: String) async -> [Candidate] {
        let payload: [String: Any] = [
            "version": "25071701", "clientType": 1, "filterValue": "",
            "uuid": "0379274D-05A0-4EB6-A89C-878C9A460426", "query": keyword,
            "retry": 0, "pagenum": 0, "isPrefetch": true, "pagesize": 20,
            "queryFrom": 0, "searchDatakey": "", "transInfo": "", "isneedQc": true,
            "preQid": "", "adClientInfo": "",
            "extraInfo": ["multi_terminal_pc": "1", "themeType": "1", "sugRelatedIds": "{}", "appVersion": ""],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let obj = await getJSON("https://pbaccess.video.qq.com/trpc.videosearch.mobile_search.MultiTerminalSearch/MbSearch?vplatform=2",
                                      headers: ["Content-Type": "application/json", "Origin": "https://v.qq.com",
                                                "Referer": "https://v.qq.com/x/search/?q=\(enc(keyword))",
                                                "Cookie": "tvfe_boss_uuid=ee8f05103d59226f; pgv_pvid=3155633511; video_platform=2; ptag=v_qq_com; main_login=qq"],
                                      body: body),
              let data = obj["data"] as? [String: Any] else { return [] }
        var rows: [[String: Any]] = []
        for box in data["areaBoxList"] as? [[String: Any]] ?? [] {
            if stringValue(box["boxId"]) == "MainNeed" {
                rows = box["itemList"] as? [[String: Any]] ?? []
                break
            }
        }
        if rows.isEmpty, let normal = data["normalList"] as? [String: Any] {
            rows = normal["itemList"] as? [[String: Any]] ?? []
        }
        let allowedTypes: Set<String> = ["电视剧", "动漫", "电影", "纪录片", "综艺", "综艺节目"]
        let movieNoise = ["花絮", "彩蛋", "幕后", "独家", "解说", "特辑", "探班",
                          "拍摄", "制作", "导演", "记录", "回顾", "盘点", "混剪", "解析", "抢先"]
        var results: [Candidate] = []
        var seen = Set<String>()
        for row in rows {
            guard let doc = row["doc"] as? [String: Any],
                  let info = row["videoInfo"] as? [String: Any] else { continue }
            let cid = stringValue(doc["id"])
            let name = stripTags(stringValue(info["title"]))
            let typeName = stringValue(info["typeName"])
            let year = Int(stringValue(info["year"])) ?? 0
            // PandaTv 的候选过滤：无年份/全网搜/不可播/短剧/非腾讯站内播放都不要，
            // 电影标题带花絮解说等字样的不是正片
            if cid.isEmpty || name.isEmpty || seen.contains(cid) { continue }
            if year <= 0 || stringValue(info["subTitle"]) == "全网搜"
                || stringValue(info["playFlag"]) == "2" { continue }
            if !allowedTypes.contains(typeName) || typeName.contains("短剧") { continue }
            let sites = (info["playSites"] as? [[String: Any]] ?? [])
                + (info["episodeSites"] as? [[String: Any]] ?? [])
            if !sites.isEmpty
                && !sites.contains(where: { stringValue($0["enName"]) == "qq" }) { continue }
            if typeName == "电影" && movieNoise.contains(where: { name.contains($0) }) { continue }
            seen.insert(cid)
            var aliases: [String] = []
            if let groups = regexGroups(#"(?:又名|别名)\s*[：:]\s*(.+)$"#,
                                        in: stringValue(info["hintWords"])),
               let tail = groups[1] {
                aliases = tail
                    .components(separatedBy: CharacterSet(charactersIn: "、,，/|"))
                    .map { stripTags($0) }
                    .filter { !$0.isEmpty && $0 != name }
            }
            let videoNum = Int(stringValue(
                (info["subjectDoc"] as? [String: Any])?["videoNum"])) ?? 0
            results.append(Candidate(
                mediaId: cid, title: name, year: year, type: typeName,
                episodeCount: typeName == "电影" ? 1 : (videoNum > 0 ? videoNum : nil),
                aliases: aliases))
        }
        return results
    }

    private static func tencentEpisodes(candidate: Candidate) async -> [EpisodeLink] {
        let cid = candidate.mediaId
        func fetchPage(_ context: String) async -> [String: Any]? {
            let pagePayload: [String: Any] = [
                "has_cache": 1,
                "page_params": [
                    "req_from": "web_vsite", "page_id": "vsite_episode_list",
                    "page_type": "detail_operation", "id_type": "1", "page_size": "",
                    "cid": cid, "vid": "", "lid": "", "page_num": "",
                    "page_context": context, "detail_page_type": "1",
                ],
            ]
            guard let b = try? JSONSerialization.data(withJSONObject: pagePayload) else { return nil }
            let obj = await getJSON("https://pbaccess.video.qq.com/trpc.universal_backend_service.page_server_rpc.PageServer/GetPageData?video_appid=3000010&vversion_name=8.2.96&vversion_platform=2",
                                    headers: ["Content-Type": "application/json", "Origin": "https://v.qq.com",
                                              "Referer": "https://v.qq.com/x/cover/\(cid).html"],
                                    body: b)
            return obj?["data"] as? [String: Any]
        }
        struct Meta { var vid, title, playTitle, unionTitle, subtitle: String }
        func extract(_ root: [String: Any]?, into out: inout [Meta],
                     seen: inout Set<String>) {
            for mList in root?["module_list_datas"] as? [[String: Any]] ?? [] {
                for mData in mList["module_datas"] as? [[String: Any]] ?? [] {
                    guard let lists = mData["item_data_lists"] as? [String: Any] else { continue }
                    for item in lists["item_datas"] as? [[String: Any]] ?? [] {
                        guard let p = item["item_params"] as? [String: Any] else { continue }
                        let vid = stringValue(p["vid"])
                        if vid.isEmpty || stringValue(p["is_trailer"]) == "1"
                            || seen.contains(vid) { continue }
                        seen.insert(vid)
                        out.append(Meta(
                            vid: vid,
                            title: stringValue(p["title"]),
                            playTitle: stringValue(p["play_title"]),
                            unionTitle: stringValue(p["union_title"]).isEmpty
                                ? stringValue(p["title"]) : stringValue(p["union_title"]),
                            subtitle: stringValue(p["video_subtitle"])))
                    }
                }
            }
        }
        guard let initial = await fetchPage("cid=\(cid)&detail_page_type=1&req_from=web_vsite&req_from_second_type=&req_type=0") else { return [] }
        var contexts: [String] = []
        outer: for mList in initial["module_list_datas"] as? [[String: Any]] ?? [] {
            for mData in mList["module_datas"] as? [[String: Any]] ?? [] {
                if let params = mData["module_params"] as? [String: Any],
                   let tabsText = params["tabs"] as? String,
                   let tabsData = tabsText.data(using: .utf8),
                   let tabs = try? JSONSerialization.jsonObject(with: tabsData) as? [[String: Any]],
                   !tabs.isEmpty {
                    contexts = tabs.map { stringValue($0["page_context"]) }
                        .filter { !$0.isEmpty }
                    break outer
                }
            }
        }
        var metas: [Meta] = []
        var seenVid = Set<String>()
        if contexts.isEmpty {
            extract(initial, into: &metas, seen: &seenVid)
        } else {
            for context in contexts.prefix(12) {
                extract(await fetchPage(context), into: &metas, seen: &seenVid)
            }
        }
        // 集名组装（PandaTv buildEpisodeTitle）：play_title 优先，union_title
        // 的「片名_03」转「片名 第3集」，纯数字标题转「第N集」，副标题补在后面
        return metas.enumerated().map { idx, ep in
            let title: String
            if candidate.type?.contains("综艺") == true {
                title = varietyEpisodeTitle([ep.playTitle, ep.title, ep.unionTitle, ep.subtitle])
            } else {
                var base = ep.playTitle.trimmingCharacters(in: .whitespaces)
                if base.isEmpty && !ep.unionTitle.isEmpty {
                    let union = ep.unionTitle.trimmingCharacters(in: .whitespaces)
                    if let groups = regexGroups(#"^(.*?)_0*(\d+)$"#, in: union),
                       let head = groups[1], !head.isEmpty, let num = groups[2] {
                        base = "\(head) 第\(num)集"
                    } else {
                        base = union
                    }
                }
                if base.isEmpty && !ep.title.isEmpty {
                    let raw = ep.title.trimmingCharacters(in: .whitespaces)
                    base = (!raw.isEmpty && raw.allSatisfy({ $0.isNumber }))
                        ? "第\(Int(raw) ?? idx + 1)集" : raw
                }
                if base.isEmpty { base = "第\(idx + 1)集" }
                base = regexReplace(#"第0+(\d+)([集话回期])"#, in: base, template: "第$1$2")
                if !ep.subtitle.isEmpty && !base.contains(ep.subtitle) {
                    base = "\(base) \(ep.subtitle)"
                }
                title = base
            }
            return EpisodeLink(
                number: extractEpisodeNumber(fromTitle: title) ?? (idx + 1),
                title: title, id: ep.vid)
        }
    }

    private static func tencentComments(link: EpisodeLink) async -> [DanmakuItem] {
        guard let base = await getJSON("https://dm.video.qq.com/barrage/base/\(link.id)"),
              let indexMap = base["segment_index"] as? [String: Any] else { return [] }
        var names: [String] = []
        for (_, value) in indexMap {
            if let entry = value as? [String: Any] {
                let name = stringValue(entry["segment_name"])
                if !name.isEmpty { names.append(name) }
            }
        }
        let urls = names.prefix(200).map { "https://dm.video.qq.com/barrage/segment/\(link.id)/\($0)" }
        var items: [DanmakuItem] = []
        for data in await fetchSegments(Array(urls)) {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = obj["barrage_list"] as? [[String: Any]] else { continue }
            for raw in list {
                let text = stringValue(raw["content"]).trimmingCharacters(in: .whitespaces)
                let time = (Double(stringValue(raw["time_offset"])) ?? -1) / 1000
                if text.isEmpty || time < 0 { continue }
                var color: UInt32 = 0xFFFFFF
                var mode = 1
                let styleText = stringValue(raw["content_style"])
                if let styleData = styleText.data(using: .utf8),
                   let style = try? JSONSerialization.jsonObject(with: styleData) as? [String: Any] {
                    if let gradients = style["gradient_colors"] as? [Any], let first = gradients.first {
                        color = parseColor(first)
                    } else if let c = style["color"] {
                        color = PlatformDanmakuService.parseColor(c)
                    }
                    let pos = Int(stringValue(style["position"])) ?? 0
                    if pos == 2 { mode = 5 } else if pos == 3 { mode = 4 }
                }
                items.append(DanmakuItem(time: time, text: text, color: color, mode: mode))
            }
        }
        return items
    }

    // MARK: 优酷（sources/youku.ts）

    private static func searchYouku(keyword: String) async -> [Candidate] {
        let searchURL = "https://search.youku.com/api/search?keyword=\(enc(keyword))&userAgent=\(enc(ua))&site=1&categories=0&ftype=0&ob=0&pg=1"
        guard let obj = await getJSON(searchURL, headers: ["Referer": "https://www.youku.com/"]),
              let comps = obj["pageComponentList"] as? [[String: Any]] else { return [] }
        let skipKeywords = ["中配版", "抢先看", "非正片", "解读", "揭秘", "赏析", "《"]
        var results: [Candidate] = []
        var seen = Set<String>()
        for comp in comps {
            guard let cd = comp["commonData"] as? [String: Any] else { continue }
            let showId = stringValue(cd["showId"])
            let rawTitle = stringValue((cd["titleDTO"] as? [String: Any])?["displayName"])
            if showId.isEmpty || rawTitle.isEmpty || seen.contains(showId) { continue }
            if stringValue(cd["isYouku"]) != "1" && stringValue(cd["hasYouku"]) != "1" { continue }
            if skipKeywords.contains(where: { rawTitle.contains($0) }) { continue }
            let name = regexReplace(#"【.+?】"#, in: stripTags(rawTitle), template: "")
                .replacingOccurrences(of: ":", with: "：")
                .trimmingCharacters(in: .whitespaces)
            if name.isEmpty { continue }
            seen.insert(showId)
            let feature = stringValue(cd["feature"])
            let count = Int(stringValue(cd["episodeTotal"])) ?? 0
            results.append(Candidate(
                mediaId: showId, title: name,
                year: yearInText(feature),
                type: mapCandidateType(stringValue(cd["cats"]) + " " + feature),
                episodeCount: count > 0 ? count : nil))
        }
        return results
    }

    private static func youkuEpisodes(candidate: Candidate) async -> [EpisodeLink] {
        let clientId = "53e6cc67237fc59a"
        var videos: [[String: Any]] = []
        var page = 1
        while page <= 4 {
            let url = "https://openapi.youku.com/v2/shows/videos.json?client_id=\(clientId)&package=com.huawei.hwvplayer.youku&ext=show&show_id=\(enc(candidate.mediaId))&page=\(page)&count=100"
            guard let pageObj = await getJSON(url),
                  let list = pageObj["videos"] as? [[String: Any]], !list.isEmpty else { break }
            videos.append(contentsOf: list)
            let total = Int(stringValue(pageObj["total"])) ?? videos.count
            if videos.count >= total { break }
            page += 1
        }
        return videos.enumerated().compactMap { idx, video in
            let vid = stringValue(video["id"])
            if vid.isEmpty { return nil }
            let displayName = stringValue(video["displayName"])
            let rawTitle = stringValue(video["title"])
            let label = candidate.type == "综艺"
                ? varietyEpisodeTitle([displayName, rawTitle])
                : (displayName.isEmpty ? rawTitle : displayName)
            let title = label.trimmingCharacters(in: .whitespaces).isEmpty
                ? "第\(idx + 1)集" : label.trimmingCharacters(in: .whitespaces)
            // 优酷 seq 是平台集序，优先于标题解析（PandaTv 同序）
            let seqText = stringValue(video["seq"])
            let seq = (!seqText.isEmpty && seqText.allSatisfy({ $0.isNumber }))
                ? Int(seqText) : nil
            return EpisodeLink(
                number: (seq != nil && seq! > 0) ? seq
                    : (extractEpisodeNumber(fromTitle: title) ?? (idx + 1)),
                title: title, id: vid)
        }
    }

    private static func youkuComments(link: EpisodeLink) async -> [DanmakuItem] {
        let appKey = "24679788"
        let clientId = "53e6cc67237fc59a"
        let salt = "MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr"
        let targetVid = link.id
        var duration = 3600.0
        if let info = await getJSON("https://openapi.youku.com/v2/videos/show.json?client_id=\(clientId)&video_id=\(enc(targetVid))&package=com.huawei.hwvplayer.youku&ext=show"),
           let d = Double(stringValue(info["duration"])), d > 0 {
            duration = d
        }
        // mtop token cookie（用独立 cookie 存储读取 _m_h5_tk）
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        guard let tkURL = URL(string: "https://acs.youku.com/h5/mtop.com.youku.aplatform.weakget/1.0/?jsv=2.5.1&appKey=\(appKey)") else { return [] }
        var tkReq = URLRequest(url: tkURL)
        tkReq.timeoutInterval = 10
        tkReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        _ = try? await session.data(for: tkReq)
        let cookies = config.httpCookieStorage?.cookies(for: tkURL) ?? []
        let tk = cookies.first { $0.name == "_m_h5_tk" }?.value ?? ""
        let tkEnc = cookies.first { $0.name == "_m_h5_tk_enc" }?.value ?? ""
        guard !tk.isEmpty, !tkEnc.isEmpty else { return [] }
        let cna = String((0..<24).map { _ in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".randomElement() ?? "a" })
        let segmentCount = min(90, Int(floor(duration / 60)) + 1)
        var items: [DanmakuItem] = []
        await withTaskGroup(of: [DanmakuItem].self) { group in
            for mat in 0..<segmentCount {
                group.addTask {
                    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
                    var msg: [String: Any] = [
                        "ctime": nowMs, "ctype": 10004, "cver": "v1.0", "guid": cna,
                        "mat": mat, "mcount": 1, "pid": 0, "sver": "3.1.0",
                        "type": 1, "vid": targetVid,
                    ]
                    guard let msgData = try? JSONSerialization.data(withJSONObject: msg) else { return [] }
                    let msgBase64 = msgData.base64EncodedString()
                    msg["msg"] = msgBase64
                    msg["sign"] = PlatformDanmakuService.md5Hex(msgBase64 + salt)
                    guard let payloadData = try? JSONSerialization.data(withJSONObject: msg),
                          let payload = String(data: payloadData, encoding: .utf8) else { return [] }
                    let t = Int(Date().timeIntervalSince1970 * 1000)
                    let sign = PlatformDanmakuService.md5Hex("\(String(tk.prefix(32)))&\(t)&\(appKey)&\(payload)")
                    let qs = "jsv=2.5.6&appKey=\(appKey)&t=\(t)&sign=\(sign)&api=mopen.youku.danmu.list&v=1.0&type=originaljson&dataType=jsonp&timeout=20000&jsonpIncPrefix=utility"
                    let form = "data=" + (payload.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? payload)
                    guard let data = await PlatformDanmakuService.request("https://acs.youku.com/h5/mopen.youku.danmu.list/1.0/?\(qs)",
                                                   headers: ["Cookie": "_m_h5_tk=\(tk);_m_h5_tk_enc=\(tkEnc);",
                                                             "Referer": "https://v.youku.com",
                                                             "Content-Type": "application/x-www-form-urlencoded"],
                                                   body: Data(form.utf8)),
                          let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let outerData = outer["data"] as? [String: Any],
                          let resultText = outerData["result"] as? String,
                          let resultData = resultText.data(using: .utf8),
                          let inner = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any],
                          let innerData = inner["data"] as? [String: Any],
                          let list = innerData["result"] as? [[String: Any]] else { return [] }
                    var out: [DanmakuItem] = []
                    for raw in list {
                        let text = stringValue(raw["content"]).trimmingCharacters(in: .whitespaces)
                        let time = (Double(stringValue(raw["playat"])) ?? -1) / 1000
                        if text.isEmpty || time < 0 { continue }
                        var color: UInt32 = 0xFFFFFF
                        var mode = 1
                        let propText = stringValue(raw["propertis"])
                        if let propData = propText.data(using: .utf8),
                           let prop = try? JSONSerialization.jsonObject(with: propData) as? [String: Any] {
                            if let c = prop["color"] { color = PlatformDanmakuService.parseColor(c) }
                            let pos = Int(stringValue(prop["pos"])) ?? 0
                            if pos == 1 { mode = 5 } else if pos == 2 { mode = 4 }
                        }
                        out.append(DanmakuItem(time: time, text: text, color: color, mode: mode))
                    }
                    return out
                }
            }
            for await chunk in group { items.append(contentsOf: chunk) }
        }
        return items
    }

    // MARK: 爱奇艺（sources/iqiyi.ts）

    private static func searchIqiyi(keyword: String) async -> [Candidate] {
        let params: [(String, String)] = [
            ("key", keyword), ("current_page", "1"), ("mode", "1"), ("source", "input"),
            ("suggest", ""), ("pcv", "13.074.22699"), ("version", "13.074.22699"),
            ("pageNum", "1"), ("pageSize", "20"), ("pu", ""),
            ("u", "f6440fc5d919dca1aea12b6aff56e1c7"), ("scale", "200"), ("token", ""),
            ("userVip", "0"), ("conduit", ""), ("vipType", "-1"), ("os", ""),
            ("osShortName", "win10"), ("dataType", ""), ("appMode", ""),
            ("ad", "{\"lm\":3,\"azd\":1000000000951,\"azt\":733,\"position\":\"feed\"}"),
            ("adExt", "{\"r\":\"2.1.5-ares6-pure\"}"),
        ]
        let qs = params.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
        guard let obj = await getJSON("https://mesh.if.iqiyi.com/portal/lw/search/homePageV3?\(qs)",
                                      headers: ["Origin": "https://www.iqiyi.com", "Referer": "https://www.iqiyi.com/"]),
              let data = obj["data"] as? [String: Any],
              let templates = data["templates"] as? [[String: Any]] else { return [] }
        var results: [Candidate] = []
        var seen = Set<String>()
        for tpl in templates {
            var albums: [[String: Any]] = []
            let templateNo = Int(stringValue(tpl["template"])) ?? 0
            if templateNo == 112 {
                albums = tpl["intentAlbumInfos"] as? [[String: Any]] ?? []
            } else if [101, 102, 103].contains(templateNo), let album = tpl["albumInfo"] as? [String: Any] {
                albums = [album]
            }
            for album in albums {
                let rawTitle = stringValue(album["title"])
                if rawTitle.isEmpty || stringValue(album["btnText"]) == "外站付费播放" { continue }
                let channel = stringValue(album["channel"])
                let mediaType: String?
                if channel.contains("电影") { mediaType = "电影" }
                else if channel.contains("动漫") { mediaType = "动漫" }
                else if channel.contains("综艺") { mediaType = "综艺" }
                else if channel.contains("纪录片") { mediaType = "纪录片" }
                else if channel.contains("电视剧") { mediaType = "电视剧" }
                else { mediaType = nil }
                guard let mediaType = mediaType else { continue }
                let name = stripTags(rawTitle).replacingOccurrences(of: ":", with: "：")
                if name.isEmpty { continue }
                var yearText = ""
                if let yearObj = album["year"] as? [String: Any] {
                    yearText = stringValue(yearObj["value"]).isEmpty
                        ? stringValue(yearObj["name"]) : stringValue(yearObj["value"])
                }
                if yearText.isEmpty { yearText = stringValue(album["superscript"]) }
                let year = (yearText.count == 4 && yearText.allSatisfy({ $0.isNumber }))
                    ? Int(yearText) : nil
                if mediaType == "电影" {
                    var qipuId = stringValue(album["qipuId"])
                    if qipuId.isEmpty { qipuId = stringValue(album["playQipuId"]) }
                    if qipuId.isEmpty || seen.contains("movie_\(qipuId)") { continue }
                    seen.insert("movie_\(qipuId)")
                    results.append(Candidate(mediaId: "movie_\(qipuId)", title: name,
                                             year: year, type: mediaType, episodeCount: 1))
                } else {
                    let pageUrl = stringValue(album["pageUrl"])
                    // 外站播放（如芒果/腾讯独播）爱奇艺没有弹幕，跳过
                    guard let range = pageUrl.range(of: "v_"),
                          let end = pageUrl[range.upperBound...].firstIndex(of: ".") else { continue }
                    let linkId = String(pageUrl[range.upperBound..<end])
                    if linkId.isEmpty || seen.contains(linkId) { continue }
                    seen.insert(linkId)
                    let videos = album["videos"] as? [Any] ?? []
                    results.append(Candidate(
                        mediaId: linkId, title: name, year: year, type: mediaType,
                        episodeCount: videos.isEmpty ? nil : videos.count,
                        extra: stringValue(album["playQipuId"])))
                }
            }
        }
        return results
    }

    private static func decodeIqiyiTvid(_ raw: String) async -> String? {
        if !raw.isEmpty && raw.allSatisfy({ $0.isNumber }) { return raw }
        guard let obj = await getJSON("https://pcw-api.iq.com/api/decode/\(enc(raw))?platformId=3&modeCode=intl&langCode=sg") else { return nil }
        let decoded = stringValue(obj["data"])
        return (!decoded.isEmpty && decoded.allSatisfy({ $0.isNumber })) ? decoded : nil
    }

    private static func iqiyiEpisodes(candidate: Candidate) async -> [EpisodeLink] {
        if candidate.mediaId.hasPrefix("movie_") {
            return [EpisodeLink(number: 1, title: "正片",
                                id: String(candidate.mediaId.dropFirst(6)))]
        }
        func fetchEpisodes(entityId: String) async -> [EpisodeLink] {
            var p: [String: String] = [
                "entity_id": entityId, "device_id": "qd5fwuaj4hunxxdgzwkcqmefeb3ww5hx",
                "auth_cookie": "", "user_id": "0", "vip_type": "-1", "vip_status": "0",
                "conduit_id": "", "pcv": "13.082.22866", "app_version": "13.082.22866",
                "ext": "", "app_mode": "standard", "scale": "100",
                "timestamp": String(Int(Date().timeIntervalSince1970 * 1000)),
                "src": "pca_tvg", "os": "", "ad_ext": "{\"r\":\"2.2.0-ares6-pure\"}",
            ]
            let sorted = p.keys.sorted().map { "\($0)=\(p[$0] ?? "")" }.joined(separator: "&")
            p["sign"] = md5Hex(sorted + "&secret_key=howcuteitis").uppercased()
            let query = p.map { "\(enc($0.key))=\(enc($0.value))" }.joined(separator: "&")
            guard let obj = await getJSON("https://www.iqiyi.com/prelw/tvg/v2/lw/base_info?\(query)",
                                          headers: ["Referer": "https://www.iqiyi.com/"]),
                  let d = obj["data"] as? [String: Any],
                  let template = d["template"] as? [String: Any],
                  let tabs = template["tabs"] as? [[String: Any]],
                  let blocks = tabs.first?["blocks"] as? [[String: Any]] else { return [] }
            var out: [EpisodeLink] = []
            var seen = Set<String>()
            func pushEpisode(_ epData: [String: Any]) {
                if Int(stringValue(epData["content_type"])) != 1 { return }
                var tvid = ""
                let playUrl = stringValue(epData["play_url"])
                if let r = playUrl.range(of: "tvid=") {
                    tvid = String(playUrl[r.upperBound...].prefix { $0.isNumber })
                }
                if tvid.isEmpty {
                    let qipu = stringValue(epData["qipu_id"])
                    if !qipu.isEmpty && qipu.allSatisfy({ $0.isNumber }) { tvid = qipu }
                }
                if tvid.isEmpty {
                    let pageUrl = stringValue(epData["page_url"])
                    if let r = pageUrl.range(of: "v_") {
                        tvid = String(pageUrl[r.upperBound...].prefix {
                            $0.isLetter || $0.isNumber || $0 == "_"
                        })
                    }
                }
                if tvid.isEmpty || seen.contains(tvid) { return }
                seen.insert(tvid)
                let title = candidate.type == "综艺"
                    ? varietyEpisodeTitle([stringValue(epData["short_display_name"]),
                                           stringValue(epData["title"])])
                    : (stringValue(epData["short_display_name"]).isEmpty
                        ? stringValue(epData["title"])
                        : stringValue(epData["short_display_name"]))
                // album_order 是平台集序，优先；没有再解析标题，解析不出留 nil
                // （选集时按位置/期数对，不能拿列表序号冒充集号）
                let order = Int(stringValue(epData["album_order"])) ?? 0
                let num = order > 0 ? order : extractEpisodeNumber(fromTitle: title)
                out.append(EpisodeLink(
                    number: num,
                    title: title.isEmpty
                        ? (num.map { "第\($0)集" } ?? "第\(out.count + 1)集") : title,
                    id: tvid))
            }
            for block in blocks {
                let bkType = stringValue(block["bk_type"])
                guard let blockData = block["data"] as? [String: Any],
                      let groups = blockData["data"] as? [[String: Any]] else { continue }
                if bkType == "video_list" && (stringValue(block["tag"]).isEmpty
                    || stringValue(block["tag"]).contains("episodes")) {
                    for group in groups {
                        for vg in group["videos"] as? [[String: Any]] ?? [] {
                            for epData in vg["data"] as? [[String: Any]] ?? [] { pushEpisode(epData) }
                        }
                    }
                } else if bkType == "album_episodes" {
                    for group in groups {
                        guard let videos = group["videos"] as? [String: Any],
                              let paged = videos["feature_paged"] as? [String: Any] else { continue }
                        for (_, value) in paged {
                            for epData in value as? [[String: Any]] ?? [] { pushEpisode(epData) }
                        }
                    }
                }
            }
            return out
        }
        var tried = Set<String>()
        for raw in [candidate.extra, candidate.mediaId] where !raw.isEmpty {
            guard let entityId = await decodeIqiyiTvid(raw),
                  !tried.contains(entityId) else { continue }
            tried.insert(entityId)
            let episodes = await fetchEpisodes(entityId: entityId)
            if !episodes.isEmpty { return episodes }
        }
        // 剧集接口失败时 playQipuId 本身通常就是第 1 集 tvid（只对第 1 集成立，
        // 选集时单条列表只会在 episode==1 时被选中）
        if !candidate.extra.isEmpty {
            return [EpisodeLink(number: 1, title: "第1集", id: candidate.extra)]
        }
        return []
    }

    private static func iqiyiComments(link: EpisodeLink) async -> [DanmakuItem] {
        guard let targetTvid = await decodeIqiyiTvid(link.id) else { return [] }
        var duration = 3600.0
        if let info = await getJSON("https://pcw-api.iqiyi.com/video/video/baseinfo/\(targetTvid)"),
           let d = info["data"] as? [String: Any] {
            if let sec = Double(stringValue(d["durationSec"])), sec > 0 { duration = sec }
            if stringValue(d["displayBarrage"]) == "false" { return [] }
        }
        let segmentCount = min(90, Int(ceil(duration / 60)))
        var urls: [String] = []
        let padded = "0000" + targetTvid
        let bulletPath = "\(padded.suffix(4).prefix(2))/\(padded.suffix(2))"
        for page in 1...segmentCount {
            let sign = String(md5Hex("\(targetTvid)_60_\(page)cbzuw1259a").suffix(8))
            urls.append("https://cmts.iqiyi.com/bullet/\(bulletPath)/\(targetTvid)_60_\(page)_\(sign).br")
        }
        var items: [DanmakuItem] = []
        for data in await fetchSegments(urls, headers: ["Accept-Encoding": "br", "Content-Type": "application/octet-stream"]) {
            guard let payload = brotliDecompress(data) else { continue }
            items.append(contentsOf: parseIqiyiPayload(payload))
        }
        return items
    }

    /// 爱奇艺分段是 raw brotli（无 Content-Encoding 头），用 Compression 框架解压
    private static func brotliDecompress(_ data: Data) -> Data? {
        if data.isEmpty { return nil }
        // 已是明文（XML 或 protobuf）时直接返回
        if data.first == 60 { return data }
        var capacity = max(data.count * 8, 65536)
        for _ in 0..<6 {
            var dst = Data(count: capacity)
            let written: Int = dst.withUnsafeMutableBytes { dstPtr in
                data.withUnsafeBytes { srcPtr in
                    compression_decode_buffer(
                        dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                        srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count,
                        nil, COMPRESSION_BROTLI)
                }
            }
            if written > 0 {
                dst.count = written
                return dst
            }
            capacity *= 4
        }
        return nil
    }

    /// 爱奇艺解压后是 protobuf（field6=时间块，内含 field2=弹幕条目）或 XML
    private static func parseIqiyiPayload(_ data: Data) -> [DanmakuItem] {
        if data.first == 60, let xml = String(data: data, encoding: .utf8) {
            func extract(_ tag: String) -> [String] {
                var out: [String] = []
                var rest = Substring(xml)
                while let open = rest.range(of: "<\(tag)>"), let close = rest.range(of: "</\(tag)>") {
                    out.append(String(rest[open.upperBound..<close.lowerBound]))
                    rest = rest[close.upperBound...]
                }
                return out
            }
            let contents = extract("content")
            let times = extract("showTime")
            let colors = extract("color")
            var items: [DanmakuItem] = []
            for (i, text) in contents.enumerated() {
                let clean = text.trimmingCharacters(in: .whitespaces)
                if clean.isEmpty { continue }
                let time = i < times.count ? (Double(times[i]) ?? 0) : 0
                let color = i < colors.count ? parseColor(colors[i]) : 0xFFFFFF
                items.append(DanmakuItem(time: time, text: clean, color: color, mode: 1))
            }
            return items
        }
        let bytes = [UInt8](data)
        var items: [DanmakuItem] = []
        var offset = 0
        while offset < bytes.count {
            guard let (key, afterKey) = readVarint(bytes, offset) else { break }
            offset = afterKey
            let field = key >> 3
            let wire = key & 7
            if field != 6 || wire != 2 {
                guard let next = skipField(bytes, offset, wire), next > offset else { break }
                offset = next
                continue
            }
            guard let (block, nextOffset) = readLengthDelimited(bytes, offset) else { break }
            offset = nextOffset
            // 时间块：field1=块起始秒（字符串），field2=弹幕条目（重复）
            var blockTime = "0"
            var entries: [[UInt8]] = []
            var inner = 0
            while inner < block.count {
                guard let (tag, afterTag) = readVarint(block, inner) else { break }
                inner = afterTag
                let fn = tag >> 3
                let wt = tag & 7
                if wt == 2 {
                    guard let (val, next) = readLengthDelimited(block, inner) else { break }
                    inner = next
                    if fn == 1 { blockTime = String(bytes: val, encoding: .utf8) ?? "0" }
                    else if fn == 2 { entries.append(val) }
                } else {
                    guard let next = skipField(block, inner, wt), next > inner else { break }
                    inner = next
                }
            }
            for entry in entries {
                var content = ""
                var showTime = ""
                var colorHex = "ffffff"
                var pos = 0
                while pos < entry.count {
                    guard let (tag, afterTag) = readVarint(entry, pos) else { break }
                    pos = afterTag
                    let fn = tag >> 3
                    let wt = tag & 7
                    if wt == 2 {
                        guard let (val, next) = readLengthDelimited(entry, pos) else { break }
                        pos = next
                        let text = String(bytes: val, encoding: .utf8) ?? ""
                        if fn == 2 { content = text }
                        else if fn == 6 { showTime = text }
                        else if fn == 8 { colorHex = text }
                    } else {
                        guard let next = skipField(entry, pos, wt), next > pos else { break }
                        pos = next
                    }
                }
                let clean = content.trimmingCharacters(in: .whitespaces)
                if clean.isEmpty { continue }
                let time = Double(showTime.isEmpty ? blockTime : showTime) ?? 0
                items.append(DanmakuItem(time: max(0, time), text: clean, color: parseColor(colorHex), mode: 1))
            }
        }
        return items
    }
}

// MARK: - m3u8 去广告（过滤广告切片 + 本地 HTTP 转发过滤后列表）
//
// 为什么用本地 HTTP 而不是 WKURLSchemeHandler / blob：
// iOS WKWebView 里 <video> 的原生 HLS 由 AVFoundation 加载，自定义 scheme
// 拦截不到媒体请求，blob: 列表 Safari/WKWebView 也不播；本地 127.0.0.1
// HTTP 是可靠路线（ATS 已 NSAllowsArbitraryLoads，localhost 本身也豁免）。
// 只在真删掉广告切片时才走本地转发，没广告/失败/直播一律直连原地址。

import Network

enum HLSAdFilter {
    /// 无 .m3u8 后缀的 HLS 地址（type=m3u8、/hls/ 路径等）也要过滤，
    /// 否则这类源的广告整段漏过。抓取时会校验 #EXTM3U，误判只浪费一次请求。
    static func looksLikeHLS(_ lower: String) -> Bool {
        if lower.contains(".m3u8") || lower.contains("playlist.m3u") { return true }
        if lower.contains(".m3u?") || lower.contains(".m3u&") || lower.hasSuffix(".m3u") { return true }
        if lower.contains("type=m3u8") || lower.contains("format=m3u8") { return true }
        if lower.contains("/hls/") || lower.contains("/hls?") { return true }
        return false
    }

    /// 返回本地转发地址（过滤后列表）；无广告或任何失败返回 nil，调用方播原地址。
    /// 整体预算约 5 秒，慢源也尽量等到列表，不阻塞起播太久。
    static func filteredPlaylistURL(original: URL, referer: String?,
                                    headers: [String: String]) async -> URL? {
        let deadline = Date().addingTimeInterval(5)
        guard let text = await fetchPlaylist(original, referer: referer,
                                             headers: headers, deadline: deadline)
        else { return nil }
        guard let filtered = await resolveMedia(text: text, base: original, depth: 0,
                                                referer: referer, headers: headers,
                                                deadline: deadline)
        else { return nil }
        return await LocalPlaylistServer.shared.publish(filtered)
    }

    /// 主列表可能套主列表（多级 CDN 跳转），递归到媒体列表再过滤；
    /// 最高码率子列表抓不到时依次试次高码率，别整单放弃漏掉广告。
    private static func resolveMedia(text: String, base: URL, depth: Int,
                                     referer: String?, headers: [String: String],
                                     deadline: Date) async -> String? {
        if text.contains("#EXT-X-STREAM-INF") {
            guard depth < 3 else { return nil }
            for variant in variantsByBandwidth(in: text, base: base).prefix(3) {
                guard let variantText = await fetchPlaylist(variant, referer: referer,
                                                            headers: headers, deadline: deadline)
                else { continue }
                if let filtered = await resolveMedia(text: variantText, base: variant,
                                                     depth: depth + 1, referer: referer,
                                                     headers: headers, deadline: deadline) {
                    return filtered
                }
            }
            return nil
        }
        return filterAds(playlist: text, base: base)
    }

    private static func fetchPlaylist(_ url: URL, referer: String?,
                                      headers: [String: String], deadline: Date) async -> String? {
        if let text = await fetchOnce(url, referer: referer, headers: headers, deadline: deadline) {
            return text
        }
        // 带 Referer 被源站拒（403）时不带再试一次，别整单放弃漏掉广告
        if let referer = referer, !referer.isEmpty, deadline.timeIntervalSinceNow > 0.5 {
            return await fetchOnce(url, referer: nil, headers: headers, deadline: deadline)
        }
        return nil
    }

    private static func fetchOnce(_ url: URL, referer: String?,
                                  headers: [String: String], deadline: Date) async -> String? {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0.3 else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = remaining
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.apple.mpegurl, application/x-mpegURL, */*",
                     forHTTPHeaderField: "Accept")
        if let referer = referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        for (key, value) in headers where key.lowercased() != "referer" {
            req.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode < 400,
              data.count < 5_000_000 else { return nil }
        // 个别源列表不是 UTF-8 或带 BOM，解码失败就整单漏过滤，这里兜底
        let decoded = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
        guard var text = decoded, text.contains("#EXTM3U") else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    private static func variantsByBandwidth(in text: String, base: URL) -> [URL] {
        var found: [(bandwidth: Int, url: URL)] = []
        var pendingBandwidth = 0
        var pendingVariant = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingVariant = true
                pendingBandwidth = 0
                if let range = line.range(of: "BANDWIDTH=") {
                    let rest = line[range.upperBound...]
                    pendingBandwidth = Int(rest.prefix(while: { $0.isNumber })) ?? 0
                }
            } else if pendingVariant, !line.isEmpty, !line.hasPrefix("#") {
                if let url = URL(string: line, relativeTo: base)?.absoluteURL {
                    found.append((pendingBandwidth, url))
                }
                pendingVariant = false
                pendingBandwidth = 0
            }
        }
        return found.sorted { $0.bandwidth > $1.bandwidth }.map { $0.url }
    }

    // MARK: 切片解析与广告判定（保守：宁可漏删，不可误删正片）

    private struct Segment {
        var tagLines: [String]      // EXTINF 及其它标签（不含 DISCONTINUITY）
        var duration: Double
        var url: URL
        var discontinuityBefore: Bool
        var cueAd: Bool             // 处于 SCTE-35 / CUE-OUT 广告区间内
        var programDate: Double?    // EXT-X-PROGRAM-DATE-TIME 时间戳
        var keySignature: String    // 生效中的 EXT-X-KEY（广告常不加密或换 key）
        var mapSignature: String    // 生效中的 EXT-X-MAP
    }

    static func filterAds(playlist text: String, base: URL) -> String? {
        let hasEndList = text.contains("#EXT-X-ENDLIST")
        var header: [String] = []
        var segments: [Segment] = []
        var pendingTags: [String] = []
        var pendingDuration: Double?
        var pendingDiscontinuity = false
        var seenSegment = false
        var inCueAd = false
        var pendingProgramDate: Double?
        var activeKeySignature = ""
        var activeMapSignature = ""
        let pdtFormatter = ISO8601DateFormatter()
        pdtFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let pdtFormatterPlain = ISO8601DateFormatter()
        pdtFormatterPlain.formatOptions = [.withInternetDateTime]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-ENDLIST") { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                    pendingDiscontinuity = true
                } else if line.hasPrefix("#EXT-X-CUE-OUT-CONT") {
                    continue // 广告区间延续标记，不进输出列表
                } else if line.hasPrefix("#EXT-X-CUE-OUT") {
                    inCueAd = true
                    continue
                } else if line.hasPrefix("#EXT-X-CUE-IN") {
                    inCueAd = false
                    continue
                } else if line.hasPrefix("#EXT-X-DATERANGE:") {
                    let upper = line.uppercased()
                    if upper.contains("SCTE35-OUT") || upper.contains("SCTE35_OUT") {
                        inCueAd = true
                        continue
                    }
                    if upper.contains("SCTE35-IN") || upper.contains("SCTE35_IN") {
                        inCueAd = false
                        continue
                    }
                    pendingTags.append(line)
                } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                    let value = String(line.dropFirst("#EXT-X-PROGRAM-DATE-TIME:".count))
                        .trimmingCharacters(in: .whitespaces)
                    pendingProgramDate = (pdtFormatter.date(from: value)
                        ?? pdtFormatterPlain.date(from: value))?.timeIntervalSince1970
                    pendingTags.append(line)
                } else if line.hasPrefix("#EXTINF:") {
                    let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                    pendingDuration = Double(value)
                    pendingTags.append(line)
                } else if !seenSegment && pendingDuration == nil {
                    if line.hasPrefix("#EXT-X-KEY:") { activeKeySignature = line }
                    if line.hasPrefix("#EXT-X-MAP:") { activeMapSignature = line }
                    header.append(line)
                } else {
                    if line.hasPrefix("#EXT-X-KEY:") { activeKeySignature = line }
                    if line.hasPrefix("#EXT-X-MAP:") { activeMapSignature = line }
                    pendingTags.append(line)
                }
            } else {
                guard let duration = pendingDuration,
                      let url = URL(string: line, relativeTo: base)?.absoluteURL else {
                    return nil // 结构看不懂就放弃过滤
                }
                segments.append(Segment(tagLines: pendingTags, duration: duration, url: url,
                                        discontinuityBefore: pendingDiscontinuity,
                                        cueAd: inCueAd,
                                        programDate: pendingProgramDate,
                                        keySignature: activeKeySignature,
                                        mapSignature: activeMapSignature))
                seenSegment = true
                pendingTags = []
                pendingDuration = nil
                pendingDiscontinuity = false
                pendingProgramDate = nil
            }
        }
        guard segments.count >= 6 else { return nil }
        // 无 ENDLIST：直播窗口通常只有几分钟；标了 VOD/EVENT 或超长列表
        // 多半是漏写 ENDLIST 的点播，照样过滤（之前门槛太高，短剧整单漏过）
        if !hasEndList {
            let total = segments.reduce(0) { $0 + $1.duration }
            let declaredVOD = header.contains {
                $0.uppercased().contains("PLAYLIST-TYPE:VOD")
                    || $0.uppercased().contains("PLAYLIST-TYPE:EVENT")
            }
            guard declaredVOD || (segments.count >= 60 && total >= 600) else { return nil }
        }

        // 主流特征：出现最多的域名与目录、时长中位数
        func dominant(_ values: [String]) -> (value: String, share: Double) {
            var counts: [String: Int] = [:]
            for value in values { counts[value, default: 0] += 1 }
            guard let top = counts.max(by: { $0.value < $1.value }) else { return ("", 0) }
            return (top.key, Double(top.value) / Double(max(1, values.count)))
        }
        let hosts = segments.map { $0.url.host ?? "" }
        let dirs = segments.map { $0.url.deletingLastPathComponent().absoluteString }
        let mainHost = dominant(hosts)
        let mainDir = dominant(dirs)
        let sortedDurations = segments.map { $0.duration }.sorted()
        let median = sortedDurations[sortedDurations.count / 2]

        // DISCONTINUITY 分组：组数太多（每片都插标记的源）则不用这条信号
        var groupOf: [Int] = []
        var groupDurations: [Double] = []
        var groupCounts: [Int] = []
        for segment in segments {
            if segment.discontinuityBefore || groupDurations.isEmpty {
                groupDurations.append(0)
                groupCounts.append(0)
            }
            groupOf.append(groupDurations.count - 1)
            groupDurations[groupDurations.count - 1] += segment.duration
            groupCounts[groupCounts.count - 1] += 1
        }
        let discontinuityUsable = groupDurations.count >= 2
            && groupDurations.count <= max(2, segments.count / 3)
        let mainGroup = groupCounts.indices.max(by: { groupCounts[$0] < groupCounts[$1] }) ?? 0

        // 文件名模式：正片切片通常同前缀+序号（如 seg001.ts），广告文件命名往往不同
        func namePattern(_ url: URL) -> String {
            let name = url.lastPathComponent.lowercased()
            return name.filter { !$0.isNumber }
        }
        let mainPattern = dominant(segments.map { namePattern($0.url) })
        let adKeywords = ["/ad/", "/ads/", "_ad_", "_ads_", "-ad-", "-ads-", "guanggao",
                          "advert", "/promo/", "_promo", "adsegment", "/gg/", "_gg_",
                          "doubleclick", "googlesyndication", "googleadservices",
                          "adservice", "adsystem", "/adserver", "smartadserver",
                          "adnxs", "rubiconproject", "pubmatic", "openx", "criteo",
                          "taboola", "outbrain", "exoclick", "trafficjunky",
                          "juicyads", "popads", "propellerads", "adsterra",
                          "clickadu", "onclickads", "/adx/", "adcreative"]
        let mainGroupShare = Double(groupCounts[mainGroup]) / Double(max(1, segments.count))
        // 中插广告会把正片切成多个大组，主组占比可能不到一半，旧规则因此漏判。
        // 改看大组总时长占比：大组（≥4分钟或≥18%总时长）合计占绝大多数时，
        // 夹在中间/两端的小组（≤3分钟、≤15%总时长）就是插入的广告块。
        let totalDurationAll = segments.reduce(0) { $0 + $1.duration }
        func isLargeGroup(_ group: Int) -> Bool {
            groupDurations[group] >= 240
                || (totalDurationAll > 0 && groupDurations[group] >= totalDurationAll * 0.18)
        }
        let largeGroupShare = totalDurationAll > 0
            ? groupDurations.indices.filter { isLargeGroup($0) }
                .reduce(0) { $0 + groupDurations[$1] } / totalDurationAll
            : 0
        func isSmallAdGroup(_ group: Int) -> Bool {
            discontinuityUsable && !isLargeGroup(group)
                && groupDurations[group] <= 180
                && groupCounts[group] * 4 <= segments.count
                && (totalDurationAll <= 0 || groupDurations[group] <= totalDurationAll * 0.15)
                && largeGroupShare >= 0.6
        }

        // 序号分析：正片切片文件名序号通常连续递增（seg001, seg002…）。
        // 同域名同目录同时长、无 DISCONTINUITY 的广告，靠序号断裂能抓出来：
        // 广告块前后正片序号恰好接上（前一片 + 步长 == 后一片），中间整块就是插入的。
        func segmentNumber(_ url: URL) -> Int? {
            let stem = url.deletingPathExtension().lastPathComponent
            var digits = ""
            var found: Int?
            for ch in stem {
                if ch.isNumber { digits.append(ch) }
                else {
                    if digits.count >= 2, let value = Int(digits) { found = value }
                    digits = ""
                }
            }
            if digits.count >= 2, let value = Int(digits) { found = value }
            return found
        }
        let numbers = segments.map { segmentNumber($0.url) }
        let numberedShare = Double(numbers.compactMap { $0 }.count) / Double(max(1, segments.count))
        var sequenceAdIndexes = Set<Int>()
        var sequenceSignalIndexes = Set<Int>()
        if numberedShare >= 0.6 {
            // 主步长：相邻序号差里最常见的正差（通常 1）
            var diffCounts: [Int: Int] = [:]
            for i in 1..<segments.count {
                if let a = numbers[i - 1], let b = numbers[i], b > a, b - a <= 10 {
                    diffCounts[b - a, default: 0] += 1
                }
            }
            let step = diffCounts.max(by: { $0.value < $1.value })?.key ?? 1
            // 按序号连续性切 run
            var runs: [(start: Int, end: Int)] = []
            var runStart = 0
            for i in 1..<segments.count {
                let continuous: Bool
                if let a = numbers[i - 1], let b = numbers[i] {
                    continuous = (b == a + step)
                } else if numbers[i - 1] == nil && numbers[i] == nil {
                    continuous = true // 连续无序号切片视为同一块（哈希名广告常见）
                } else {
                    continuous = false
                }
                if !continuous {
                    runs.append((runStart, i - 1))
                    runStart = i
                }
            }
            runs.append((runStart, segments.count - 1))
            if runs.count >= 2, let mainRun = runs.max(by: { $0.end - $0.start < $1.end - $1.start }) {
                let mainRunShare = Double(mainRun.end - mainRun.start + 1) / Double(segments.count)
                for run in runs where run.start != mainRun.start {
                    let count = run.end - run.start + 1
                    let duration = (run.start...run.end).reduce(0) { $0 + segments[$1].duration }
                    guard count * 4 <= segments.count, duration <= 180 else { continue }
                    // 前后正片序号接得上 = 铁证插入块
                    let before = run.start > 0 ? numbers[run.start - 1] : nil
                    let after = run.end + 1 < segments.count ? numbers[run.end + 1] : nil
                    let spliced: Bool
                    if let before = before, let after = after {
                        spliced = (after == before + step)
                    } else {
                        spliced = false
                    }
                    let atEdgeRun = run.start == 0 || run.end == segments.count - 1
                    if spliced && mainRunShare >= 0.5 {
                        for i in run.start...run.end { sequenceAdIndexes.insert(i) }
                    } else if atEdgeRun && mainRunShare >= 0.7 && duration <= 120 {
                        for i in run.start...run.end { sequenceSignalIndexes.insert(i) }
                    } else if mainRunShare >= 0.7 {
                        for i in run.start...run.end { sequenceSignalIndexes.insert(i) }
                    }
                }
            }
        }

        // 时长众数：正片切片时长通常整齐划一（如全是 6.000），广告时长往往对不齐
        let roundedDurations = segments.map { Int(($0.duration * 10).rounded()) }
        var durationCounts: [Int: Int] = [:]
        for value in roundedDurations { durationCounts[value, default: 0] += 1 }
        let modeDuration = durationCounts.max(by: { $0.value < $1.value })
        let modeShare = Double(modeDuration?.value ?? 0) / Double(max(1, segments.count))
        // 扩展名 / EXTINF 标题 / 查询串形态
        let mainExt = dominant(segments.map { $0.url.pathExtension.lowercased() })
        func extinfTitle(_ segment: Segment) -> String {
            for tag in segment.tagLines where tag.hasPrefix("#EXTINF:") {
                if let comma = tag.firstIndex(of: ",") {
                    return String(tag[tag.index(after: comma)...])
                        .trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
            return ""
        }
        let titles = segments.map { extinfTitle($0) }
        let mainTitle = dominant(titles)
        // 查询串形态 / 路径深度 / 文件名长度 / KEY / MAP：广告块常与正片不一致
        func queryShape(_ url: URL) -> String {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return items.map { $0.name.lowercased() }.sorted().joined(separator: ",")
        }
        let mainQuery = dominant(segments.map { queryShape($0.url) })
        let mainDepth = dominant(segments.map { String($0.url.pathComponents.count) })
        let mainStemLength = dominant(segments.map {
            String($0.url.deletingPathExtension().lastPathComponent.count)
        })
        let mainKey = dominant(segments.map { $0.keySignature })
        let mainMap = dominant(segments.map { $0.mapSignature })
        // 重复切片：同一广告素材常在片头/中插/片尾重复出现，正片切片不重复
        var urlCounts: [String: Int] = [:]
        for segment in segments { urlCounts[segment.url.absoluteString, default: 0] += 1 }
        var duplicateIndexes = Set<Int>()
        for (index, segment) in segments.enumerated()
        where (urlCounts[segment.url.absoluteString] ?? 0) >= 2 {
            let adjacentDuplicate = (index > 0 && segments[index - 1].url == segment.url)
                || (index + 1 < segments.count && segments[index + 1].url == segment.url)
            if !adjacentDuplicate { duplicateIndexes.insert(index) }
        }
        // PROGRAM-DATE-TIME 跳变：广告插入后时间戳常倒退或跳跃，正片应连续推进
        var pdtSignalIndexes = Set<Int>()
        for index in 1..<segments.count {
            guard let prev = segments[index - 1].programDate,
                  let current = segments[index].programDate else { continue }
            let expected = prev + segments[index - 1].duration
            if current < prev - 1 || abs(current - expected) > max(3, segments[index - 1].duration) {
                pdtSignalIndexes.insert(index)
            }
        }

        var adIndexes = Set<Int>()
        var strongAdIndexes = Set<Int>()
        var signalCounts = [Int](repeating: 0, count: segments.count)
        for (index, segment) in segments.enumerated() {
            var signals = 0
            let differentHost = (segment.url.host ?? "") != mainHost.value && mainHost.share >= 0.7
            if differentHost { signals += 1 }
            if segment.url.deletingLastPathComponent().absoluteString != mainDir.value
                && mainDir.share >= 0.7 { signals += 1 }
            // DISCONTINUITY 包围的小段（赌博广告常见：同域名同目录，只靠这个标记区分）
            let inSmallGroup = discontinuityUsable
                && groupOf[index] != mainGroup
                && groupDurations[groupOf[index]] <= 180
                && groupCounts[groupOf[index]] * 4 <= segments.count
            if inSmallGroup { signals += 1 }
            if segment.cueAd { signals += 2 }
            if median > 0, segment.duration < median * 0.5 || segment.duration > median * 1.8 {
                signals += 1
            } else if modeShare >= 0.5, let mode = modeDuration?.key, mode > 0 {
                // 正片时长整齐时，偏离众数超过 25% 或 1.5 秒也算一条信号
                let modeSeconds = Double(mode) / 10
                if abs(segment.duration - modeSeconds) > max(modeSeconds * 0.25, 1.5) {
                    signals += 1
                }
            }
            if sequenceSignalIndexes.contains(index) { signals += 1 }
            if mainExt.share >= 0.8, segment.url.pathExtension.lowercased() != mainExt.value {
                signals += 1
            }
            if mainTitle.share >= 0.8, titles[index] != mainTitle.value, !titles[index].isEmpty {
                signals += 1
            }
            if namePattern(segment.url) != mainPattern.value && mainPattern.share >= 0.7 {
                signals += 1
            }
            if mainQuery.share >= 0.8, queryShape(segment.url) != mainQuery.value {
                signals += 1
            }
            if mainDepth.share >= 0.8,
               String(segment.url.pathComponents.count) != mainDepth.value {
                signals += 1
            }
            if mainStemLength.share >= 0.7, let mainLength = Int(mainStemLength.value),
               abs(segment.url.deletingPathExtension().lastPathComponent.count - mainLength) >= 8 {
                signals += 1
            }
            if mainKey.share >= 0.6, segment.keySignature != mainKey.value {
                signals += 1
            }
            if mainMap.share >= 0.6, !mainMap.value.isEmpty,
               segment.mapSignature != mainMap.value {
                signals += 1
            }
            if duplicateIndexes.contains(index) { signals += 1 }
            if pdtSignalIndexes.contains(index) { signals += 1 }
            let path = segment.url.absoluteString.lowercased()
            let fileName = segment.url.lastPathComponent.lowercased()
            let keywordHit = adKeywords.contains { path.contains($0) }
                || fileName.hasPrefix("ad_") || fileName.hasPrefix("ads_")
                || fileName.hasPrefix("ad-") || fileName.hasPrefix("ads-")
            if keywordHit { signals += 1 }
            signalCounts[index] = signals
            // 片头/片尾段更激进：广告最常插在开头结尾
            let atEdge = groupOf[index] == 0 || groupOf[index] == groupDurations.count - 1
            // 强信号单判：
            // - 主流域名占比极高时的异域名切片
            // - 主组占绝大多数时，DISCONTINUITY 小段（≤90秒）直接判广告
            // - URL 含广告关键词且不在主组
            let strongHost = differentHost && mainHost.share >= 0.8
            let strongGroup = isSmallAdGroup(groupOf[index])
                || (inSmallGroup && mainGroupShare >= 0.5)
            let strongKeyword = keywordHit && groupOf[index] != mainGroup
            let strongCue = segment.cueAd
            let edgeAd = atEdge && discontinuityUsable && groupOf[index] != mainGroup
                && groupDurations[groupOf[index]] <= 180 && signals >= 1
            let strongSequence = sequenceAdIndexes.contains(index)
            if signals >= 2 || strongHost || strongGroup || strongKeyword || edgeAd
                || strongSequence || strongCue {
                adIndexes.insert(index)
                if strongHost || strongGroup || strongKeyword || strongSequence || strongCue {
                    strongAdIndexes.insert(index)
                }
            }
        }

        // 整块判定：广告块每片可能只有一个弱信号（如只换了目录），逐片看漏判，
        // 整块看很明显——被正片夹住（或在两端）、时长≤2.5分钟、占少数、
        // 块内共享同一非主流特征，就整块判广告。正片换 CDN 通常换了不换回，
        // 被正片两边夹住的异类块基本是插入的。
        let mainLikeDuration = segments.indices
            .filter { signalCounts[$0] == 0 }
            .reduce(0) { $0 + segments[$1].duration }
        if totalDurationAll > 0, mainLikeDuration >= totalDurationAll * 0.6 {
            var blockStart: Int?
            func flushBlock(end: Int) {
                guard let start = blockStart else { return }
                blockStart = nil
                let count = end - start + 1
                let duration = (start...end).reduce(0) { $0 + segments[$1].duration }
                guard duration <= 150, count * 5 <= segments.count else { return }
                let boundedLeft = start == 0 || signalCounts[start - 1] == 0
                let boundedRight = end == segments.count - 1 || signalCounts[end + 1] == 0
                guard boundedLeft, boundedRight else { return }
                let atEdgeBlock = start == 0 || end == segments.count - 1
                let hasDiscontinuityBoundary = segments[start].discontinuityBefore
                    || (end + 1 < segments.count && segments[end + 1].discontinuityBefore)
                // 块内共享特征：同目录/同域名/同命名/同 key 且都不是主流
                func sharedTrait(_ values: [String], main: String, mainShare: Double) -> Bool {
                    guard mainShare >= 0.6, let first = values.first, first != main else {
                        return false
                    }
                    return values.allSatisfy { $0 == first }
                }
                let range = Array(start...end)
                let shared = sharedTrait(range.map {
                        segments[$0].url.deletingLastPathComponent().absoluteString
                    }, main: mainDir.value, mainShare: mainDir.share)
                    || sharedTrait(range.map { segments[$0].url.host ?? "" },
                                   main: mainHost.value, mainShare: mainHost.share)
                    || sharedTrait(range.map { namePattern(segments[$0].url) },
                                   main: mainPattern.value, mainShare: mainPattern.share)
                    || sharedTrait(range.map { segments[$0].keySignature },
                                   main: mainKey.value, mainShare: mainKey.share)
                    || range.allSatisfy { sequenceSignalIndexes.contains($0) }
                    || range.allSatisfy { segments[$0].cueAd }
                let averageSignals = Double(range.reduce(0) { $0 + signalCounts[$1] })
                    / Double(max(1, count))
                // 两边夹住 + 共享特征：强判；两端块更谨慎，要有断点标记或信号更密
                let promote = shared && (!atEdgeBlock || hasDiscontinuityBoundary
                    || averageSignals >= 1.5
                    || (duration <= 90 && mainLikeDuration >= totalDurationAll * 0.75))
                if promote {
                    for i in range {
                        adIndexes.insert(i)
                        strongAdIndexes.insert(i)
                    }
                }
            }
            for index in segments.indices {
                if signalCounts[index] >= 1 {
                    if blockStart == nil { blockStart = index }
                } else if blockStart != nil {
                    flushBlock(end: index - 1)
                }
            }
            if blockStart != nil { flushBlock(end: segments.count - 1) }
        }
        // 短列表只信强信号，避免误删
        if segments.count < 12 {
            adIndexes = strongAdIndexes
        }
        guard !adIndexes.isEmpty else { return nil }

        // 安全阀：删太多说明判定不可信；先退到只删强信号，还超限才放弃过滤
        let totalDuration = segments.reduce(0) { $0 + $1.duration }
        func withinValve(_ indexes: Set<Int>) -> Bool {
            let removed = indexes.reduce(0) { $0 + segments[$1].duration }
            return segments.count - indexes.count >= 5
                && indexes.count * 10 <= segments.count * 3
                && removed <= totalDuration * 0.25
        }
        if !withinValve(adIndexes) {
            guard !strongAdIndexes.isEmpty, withinValve(strongAdIndexes) else { return nil }
            adIndexes = strongAdIndexes
        }
        let kept = segments.indices.filter { !adIndexes.contains($0) }

        // 重组列表：标签里 URI= 改绝对地址，切片改绝对地址直连源站
        func absolutizeTag(_ line: String) -> String {
            guard let range = line.range(of: "URI=\"") else { return line }
            let rest = line[range.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return line }
            let uri = String(rest[..<end])
            guard let absolute = URL(string: uri, relativeTo: base)?.absoluteURL.absoluteString
            else { return line }
            return String(line[..<range.upperBound]) + absolute + String(rest[end...])
        }
        var output: [String] = []
        var hasTargetDuration = false
        let maxKept = kept.map { segments[$0].duration }.max() ?? 0
        for line in header {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                hasTargetDuration = true
                let declared = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 0
                output.append("#EXT-X-TARGETDURATION:\(Int(max(declared, ceil(maxKept))))")
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") {
                continue
            } else {
                output.append(absolutizeTag(line))
            }
        }
        if !hasTargetDuration {
            output.append("#EXT-X-TARGETDURATION:\(Int(ceil(maxKept)))")
        }
        // KEY/MAP 可能只出现在被删段前：跟踪生效中的 KEY/MAP，必要时补回
        var activeKey: String?
        var activeMap: String?
        var emittedKey: String?
        var emittedMap: String?
        for line in header {
            if line.hasPrefix("#EXT-X-KEY:") { activeKey = absolutizeTag(line); emittedKey = activeKey }
            if line.hasPrefix("#EXT-X-MAP:") { activeMap = absolutizeTag(line); emittedMap = activeMap }
        }
        for (index, segment) in segments.enumerated() {
            for tag in segment.tagLines {
                if tag.hasPrefix("#EXT-X-KEY:") { activeKey = absolutizeTag(tag) }
                if tag.hasPrefix("#EXT-X-MAP:") { activeMap = absolutizeTag(tag) }
            }
            guard !adIndexes.contains(index) else { continue }
            if let activeKey = activeKey, activeKey != emittedKey {
                output.append(activeKey)
                emittedKey = activeKey
            }
            if let activeMap = activeMap, activeMap != emittedMap {
                output.append(activeMap)
                emittedMap = activeMap
            }
            for tag in segment.tagLines {
                if tag.hasPrefix("#EXT-X-KEY:") { emittedKey = absolutizeTag(tag) }
                if tag.hasPrefix("#EXT-X-MAP:") { emittedMap = absolutizeTag(tag) }
                output.append(absolutizeTag(tag))
            }
            output.append(segment.url.absoluteString)
        }
        output.append("#EXT-X-ENDLIST")
        return output.joined(separator: "\n") + "\n"
    }
}

/// 本地 HTTP 服务：只转发过滤后的 m3u8 列表，切片仍直连源站
final class LocalPlaylistServer {
    static let shared = LocalPlaylistServer()
    private let queue = DispatchQueue(label: "cattv.playlist.server")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var playlists: [String: Data] = [:]
    private var order: [String] = []

    func publish(_ playlist: String) async -> URL? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.startIfNeeded { ready in
                    guard ready, self.port > 0 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let token = UUID().uuidString
                    self.playlists[token] = Data(playlist.utf8)
                    self.order.append(token)
                    while self.order.count > 8 {
                        self.playlists.removeValue(forKey: self.order.removeFirst())
                    }
                    continuation.resume(returning: URL(string: "http://127.0.0.1:\(self.port)/\(token).m3u8"))
                }
            }
        }
    }

    private func startIfNeeded(completion: @escaping (Bool) -> Void) {
        if listener != nil {
            completion(port > 0)
            return
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else {
            completion(false)
            return
        }
        self.listener = listener
        var completed = false
        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            self.queue.async {
                switch state {
                case .ready:
                    self.port = listener.port?.rawValue ?? 0
                    if !completed { completed = true; completion(self.port > 0) }
                case .failed, .cancelled:
                    self.listener = nil
                    self.port = 0
                    if !completed { completed = true; completion(false) }
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        // 兜底超时，避免 publish 永远挂起
        queue.asyncAfter(deadline: .now() + 1) {
            if !completed { completed = true; completion(false) }
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self = self else { connection.cancel(); return }
            var body = Data()
            var status = "404 Not Found"
            if let data = data, let request = String(data: data, encoding: .utf8),
               let firstLine = request.components(separatedBy: "\r\n").first {
                // GET /<token>.m3u8 HTTP/1.1
                let parts = firstLine.split(separator: " ")
                if parts.count >= 2 {
                    let path = String(parts[1])
                    let token = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        .replacingOccurrences(of: ".m3u8", with: "")
                    self.queue.async {
                        if let playlist = self.playlists[token] {
                            body = playlist
                            status = "200 OK"
                        }
                        self.respond(connection, status: status, body: body)
                    }
                    return
                }
            }
            respond(connection, status: status, body: body)
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: application/vnd.apple.mpegurl\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

// rebuild 240

// rebuild 242
