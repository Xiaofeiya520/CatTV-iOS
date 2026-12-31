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

// MARK: - 五大平台弹幕（腾讯/爱奇艺/优酷/芒果TV/B站）
// 参考 PandaTv（MIT, 7788dev）danmu 实现的接口与匹配逻辑，Swift 简化重写。
// 流程：各平台并行 搜片 -> 对集 -> 分段拉弹幕，合并去重后返回。

enum PlatformDanmakuService {

    // MARK: 入口

    static func fetch(title: String, episode: String) async -> [DanmakuItem] {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return [] }
        let epNumber = episodeNumber(episode)
        var all: [DanmakuItem] = []
        await withTaskGroup(of: [DanmakuItem].self) { group in
            group.addTask { await PlatformDanmakuService.fetchMango(title: cleanTitle, ep: epNumber) }
            group.addTask { await PlatformDanmakuService.fetchBilibili(title: cleanTitle, ep: epNumber) }
            group.addTask { await PlatformDanmakuService.fetchTencent(title: cleanTitle, ep: epNumber) }
            group.addTask { await PlatformDanmakuService.fetchYouku(title: cleanTitle, ep: epNumber) }
            group.addTask { await PlatformDanmakuService.fetchIqiyi(title: cleanTitle, ep: epNumber) }
            for await items in group { all.append(contentsOf: items) }
        }
        // 去重：同一 30 秒桶内相同文本只留一条（多平台重复弹幕很多）
        var seen = Set<String>()
        var deduped: [DanmakuItem] = []
        for item in all.sorted(by: { $0.time < $1.time }) {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || item.time < 0 { continue }
            let key = "\(Int(item.time / 30)):\(text)"
            if seen.contains(key) { continue }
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

    // MARK: 通用工具

    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private static func episodeNumber(_ episode: String) -> Int {
        let digits = episode.filter { $0.isNumber }
        if let n = Int(digits), n > 0 { return n }
        return 1
    }

    private static func normalize(_ s: String) -> String {
        var t = s.lowercased()
        for ch in [" ", "　", "：", ":", "《", "》", "·", "-", "_", "（", "）", "(", ")"] {
            t = t.replacingOccurrences(of: ch, with: "")
        }
        return t
    }

    /// 候选标题打分：完全相等最高，包含次之，不相关返回 -1
    private static func titleScore(candidate: String, wanted: String) -> Int {
        let c = normalize(candidate)
        let w = normalize(wanted)
        if c.isEmpty || w.isEmpty { return -1 }
        if c == w { return 100 }
        if c.hasPrefix(w) || w.hasPrefix(c) { return 80 }
        if c.contains(w) || w.contains(c) { return 60 }
        return -1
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

    // MARK: 芒果TV

    private static func fetchMango(title: String, ep: Int) async -> [DanmakuItem] {
        let hour = Int(Date().timeIntervalSince1970 / 3600)
        let did = md5Hex("panda-danmu-mango-\(hour)")
        let seq = md5Hex("\(did).\(Int(Date().timeIntervalSince1970 * 1000))")
        let searchURL = "https://mobileso.bz.mgtv.com/aphone/search/rebirth/v2?q=\(enc(title))&_support=10100001&device=23127PN0CC&osVersion=16&appVersion=9.3.3&did=\(did)&mac=\(did)&seqId=\(seq)&ticket=&userId=0&osType=android&type=10&abroad=0"
        guard let obj = await getJSON(searchURL, headers: ["User-Agent": "Dalvik/2.1.0 (Linux; U; Android 16; 23127PN0CC Build/AP1A.240505.003)"]),
              let data = obj["data"] as? [String: Any],
              let contents = data["contents"] as? [[String: Any]] else { return [] }
        // 优先 mediaRebirthV2 媒体块；没有时退化为出现最多的 clipId（合集 ID）
        var bestID = ""
        var bestScore = -1
        var clipCounts: [String: Int] = [:]
        for block in contents {
            let items = block["data"] as? [[String: Any]] ?? []
            for item in items {
                let clipId = stringValue(item["clipId"])
                if clipId.isEmpty { continue }
                clipCounts[clipId, default: 0] += 1
                if stringValue(block["type"]) == "mediaRebirthV2" {
                    let name = stripTags(stringValue(item["title"]))
                    let score = titleScore(candidate: name, wanted: title)
                    if score > bestScore { bestScore = score; bestID = clipId }
                }
            }
        }
        if bestID.isEmpty {
            // 搜索结果里反复出现的 clipId 即该剧合集
            if let top = clipCounts.max(by: { $0.value < $1.value }), top.value >= 2 {
                bestID = top.key
            } else { return [] }
        }
        let cid = bestID
        // 剧集列表（可能按月分页）
        func fetchMonth(_ month: String) async -> [String: Any]? {
            let url = "https://pcweb.api.mgtv.com/variety/showlist?allowedRC=1&collection_id=\(cid)&month=\(month)&page=1&_support=10000000"
            let obj = await getJSON(url, headers: ["Referer": "https://www.mgtv.com/"])
            return obj?["data"] as? [String: Any]
        }
        guard let first = await fetchMonth(""), let firstList = first["list"] as? [[String: Any]], !firstList.isEmpty else { return [] }
        var episodes = firstList
        let months = (first["tab_m"] as? [[String: Any]] ?? []).dropFirst().prefix(5).map { stringValue($0["m"]) }.filter { !$0.isEmpty }
        for month in months {
            if let page = await fetchMonth(month), let list = page["list"] as? [[String: Any]] {
                episodes.append(contentsOf: list)
            }
        }
        let blacklist = ["抢先", "加更", "花絮", "预告", "特辑", "彩蛋", "专访", "幕后", "纯享", "未播", "番外", "片花", "看点", "速看", "解读"]
        var seenVid = Set<String>()
        var picked: (vid: String, duration: Double)?
        var fallback: (vid: String, duration: Double)?
        var index = 0
        for item in episodes {
            let vid = stringValue(item["video_id"])
            if vid.isEmpty || seenVid.contains(vid) || stringValue(item["isnew"]) == "2" { continue }
            let full = stringValue(item["t2"]) + " " + stringValue(item["t1"]) + " " + stringValue(item["t3"])
            if blacklist.contains(where: { full.contains($0) }) { continue }
            seenVid.insert(vid)
            index += 1
            let num = Int(stringValue(item["t2"]).filter { $0.isNumber }) ?? index
            let dur = timeToSeconds(stringValue(item["time"]))
            if fallback == nil { fallback = (vid, dur) }
            if num == ep { picked = (vid, dur); break }
        }
        guard let target = picked ?? (ep == 1 ? fallback : nil) else { return [] }
        var duration = target.duration
        if duration <= 0 {
            if let info = await getJSON("https://pcweb.api.mgtv.com/video/info?cid=\(cid)&vid=\(target.vid)"),
               let d = info["data"] as? [String: Any], let i = d["info"] as? [String: Any] {
                duration = timeToSeconds(stringValue(i["time"]))
            }
        }
        if duration <= 0 { duration = 3600 }
        // CDN 分段地址
        var cdnHost = ""
        var cdnVersion = ""
        if let ctl = await getJSON("https://galaxy.bz.mgtv.com/getctlbarrage?version=8.1.39&abroad=0&uuid=&os=10.15.7&platform=0&mac=&vid=\(target.vid)&pid=&cid=\(cid)&ticket="),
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
                urls.append("https://galaxy.bz.mgtv.com/rdbarrage?vid=\(target.vid)&cid=\(cid)&time=\(i * 60000)")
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

    // MARK: B站

    private static func fetchBilibili(title: String, ep: Int) async -> [DanmakuItem] {
        // WBI 签名 key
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
        var bestSeason = ""
        var bestScore = -1
        for type in ["media_bangumi", "media_ft"] {
            let qs = signedQuery(["keyword": title, "search_type": type])
            guard let obj = await getJSON("https://api.bilibili.com/x/web-interface/wbi/search/type?\(qs)",
                                          headers: ["Referer": "https://www.bilibili.com/"]),
                  let d = obj["data"] as? [String: Any],
                  let result = d["result"] as? [[String: Any]] else { continue }
            for item in result {
                let seasonId = stringValue(item["season_id"])
                if seasonId.isEmpty { continue }
                let name = stripTags(stringValue(item["title"]))
                let score = titleScore(candidate: name, wanted: title)
                if score > bestScore { bestScore = score; bestSeason = seasonId }
            }
        }
        guard !bestSeason.isEmpty, bestScore >= 0 else { return [] }
        // 剧集列表
        var cid = ""
        var aid = ""
        var duration = 0.0
        for api in ["https://api.bilibili.com/pgc/view/web/season?season_id=\(bestSeason)",
                    "https://api.bilibili.com/pgc/web/season/section?season_id=\(bestSeason)"] {
            guard let obj = await getJSON(api, headers: ["Referer": "https://www.bilibili.com/"]),
                  let result = obj["result"] as? [String: Any] else { continue }
            var rawEps: [[String: Any]] = []
            if let main = result["main_section"] as? [String: Any], let eps = main["episodes"] as? [[String: Any]] {
                rawEps = eps
            } else if let eps = result["episodes"] as? [[String: Any]] {
                rawEps = eps
            }
            if rawEps.isEmpty { continue }
            for (idx, item) in rawEps.enumerated() {
                let num = Int(stringValue(item["title"]).filter { $0.isNumber }) ?? (idx + 1)
                if num == ep || (ep == 1 && idx == 0) {
                    cid = stringValue(item["cid"])
                    aid = stringValue(item["aid"])
                    duration = (Double(stringValue(item["duration"])) ?? 0) / 1000
                    break
                }
            }
            if !cid.isEmpty { break }
        }
        guard !cid.isEmpty else { return [] }
        let segmentCount = duration > 0 ? min(25, Int(ceil(duration / 360))) : 12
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

    // MARK: 腾讯视频

    private static func fetchTencent(title: String, ep: Int) async -> [DanmakuItem] {
        let payload: [String: Any] = [
            "version": "25071701", "clientType": 1, "filterValue": "",
            "uuid": "0379274D-05A0-4EB6-A89C-878C9A460426", "query": title,
            "retry": 0, "pagenum": 0, "isPrefetch": true, "pagesize": 20,
            "queryFrom": 0, "searchDatakey": "", "transInfo": "", "isneedQc": true,
            "preQid": "", "adClientInfo": "",
            "extraInfo": ["multi_terminal_pc": "1", "themeType": "1", "sugRelatedIds": "{}", "appVersion": ""],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let obj = await getJSON("https://pbaccess.video.qq.com/trpc.videosearch.mobile_search.MultiTerminalSearch/MbSearch?vplatform=2",
                                      headers: ["Content-Type": "application/json", "Origin": "https://v.qq.com",
                                                "Referer": "https://v.qq.com/x/search/?q=\(enc(title))",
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
        var bestCID = ""
        var bestScore = -1
        for row in rows {
            guard let doc = row["doc"] as? [String: Any], let info = row["videoInfo"] as? [String: Any] else { continue }
            let cid = stringValue(doc["id"])
            let name = stripTags(stringValue(info["title"]))
            if cid.isEmpty || name.isEmpty { continue }
            let score = titleScore(candidate: name, wanted: title)
            if score > bestScore { bestScore = score; bestCID = cid }
        }
        guard !bestCID.isEmpty, bestScore >= 0 else { return [] }
        // 剧集列表
        func fetchPage(_ context: String) async -> [String: Any]? {
            let pagePayload: [String: Any] = [
                "has_cache": 1,
                "page_params": [
                    "req_from": "web_vsite", "page_id": "vsite_episode_list",
                    "page_type": "detail_operation", "id_type": "1", "page_size": "",
                    "cid": bestCID, "vid": "", "lid": "", "page_num": "",
                    "page_context": context, "detail_page_type": "1",
                ],
            ]
            guard let b = try? JSONSerialization.data(withJSONObject: pagePayload) else { return nil }
            let obj = await getJSON("https://pbaccess.video.qq.com/trpc.universal_backend_service.page_server_rpc.PageServer/GetPageData?video_appid=3000010&vversion_name=8.2.96&vversion_platform=2",
                                    headers: ["Content-Type": "application/json", "Origin": "https://v.qq.com",
                                              "Referer": "https://v.qq.com/x/cover/\(bestCID).html"],
                                    body: b)
            return obj?["data"] as? [String: Any]
        }
        func extractEpisodes(_ root: [String: Any]?) -> [(vid: String, title: String)] {
            var out: [(String, String)] = []
            for mList in root?["module_list_datas"] as? [[String: Any]] ?? [] {
                for mData in mList["module_datas"] as? [[String: Any]] ?? [] {
                    guard let lists = mData["item_data_lists"] as? [String: Any] else { continue }
                    for item in lists["item_datas"] as? [[String: Any]] ?? [] {
                        guard let p = item["item_params"] as? [String: Any] else { continue }
                        let vid = stringValue(p["vid"])
                        if vid.isEmpty || stringValue(p["is_trailer"]) == "1" { continue }
                        let t = stringValue(p["play_title"]).isEmpty
                            ? stringValue(p["union_title"]) + " " + stringValue(p["title"])
                            : stringValue(p["play_title"])
                        out.append((vid, t))
                    }
                }
            }
            return out
        }
        guard let initial = await fetchPage("cid=\(bestCID)&detail_page_type=1&req_from=web_vsite&req_from_second_type=&req_type=0") else { return [] }
        var contexts: [String] = []
        for mList in initial["module_list_datas"] as? [[String: Any]] ?? [] {
            for mData in mList["module_datas"] as? [[String: Any]] ?? [] {
                if let params = mData["module_params"] as? [String: Any],
                   let tabsText = params["tabs"] as? String,
                   let tabsData = tabsText.data(using: .utf8),
                   let tabs = try? JSONSerialization.jsonObject(with: tabsData) as? [[String: Any]] {
                    contexts = tabs.map { stringValue($0["page_context"]) }.filter { !$0.isEmpty }
                }
            }
        }
        var episodes: [(vid: String, title: String)] = []
        if contexts.isEmpty {
            episodes = extractEpisodes(initial)
        } else {
            for context in contexts.prefix(12) {
                episodes.append(contentsOf: extractEpisodes(await fetchPage(context)))
            }
        }
        var seenVid = Set<String>()
        var targetVid = ""
        var fallbackVid = ""
        var index = 0
        for item in episodes {
            if seenVid.contains(item.vid) { continue }
            seenVid.insert(item.vid)
            index += 1
            if fallbackVid.isEmpty { fallbackVid = item.vid }
            let num = Int(item.title.filter { $0.isNumber }) ?? index
            if num == ep { targetVid = item.vid; break }
        }
        if targetVid.isEmpty && ep == 1 { targetVid = fallbackVid }
        guard !targetVid.isEmpty else { return [] }
        // 弹幕分段
        guard let base = await getJSON("https://dm.video.qq.com/barrage/base/\(targetVid)"),
              let indexMap = base["segment_index"] as? [String: Any] else { return [] }
        var names: [String] = []
        for (_, value) in indexMap {
            if let entry = value as? [String: Any] {
                let name = stringValue(entry["segment_name"])
                if !name.isEmpty { names.append(name) }
            }
        }
        let urls = names.prefix(200).map { "https://dm.video.qq.com/barrage/segment/\(targetVid)/\($0)" }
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

    // MARK: 优酷

    private static func fetchYouku(title: String, ep: Int) async -> [DanmakuItem] {
        let appKey = "24679788"
        let clientId = "53e6cc67237fc59a"
        let salt = "MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr"
        let searchURL = "https://search.youku.com/api/search?keyword=\(enc(title))&userAgent=\(enc(ua))&site=1&categories=0&ftype=0&ob=0&pg=1"
        guard let obj = await getJSON(searchURL, headers: ["Referer": "https://www.youku.com/"]),
              let comps = obj["pageComponentList"] as? [[String: Any]] else { return [] }
        var bestShow = ""
        var bestScore = -1
        for comp in comps {
            guard let cd = comp["commonData"] as? [String: Any] else { continue }
            let showId = stringValue(cd["showId"])
            let isYouku = Int(stringValue(cd["isYouku"])) ?? 0
            let hasYouku = Int(stringValue(cd["hasYouku"])) ?? 0
            if showId.isEmpty || (isYouku != 1 && hasYouku != 1) { continue }
            let name = stripTags(stringValue((cd["titleDTO"] as? [String: Any])?["displayName"]))
            if name.contains("解读") || name.contains("揭秘") || name.contains("抢先看") { continue }
            let score = titleScore(candidate: name, wanted: title)
            if score > bestScore { bestScore = score; bestShow = showId }
        }
        guard !bestShow.isEmpty, bestScore >= 0 else { return [] }
        // 剧集
        var videos: [[String: Any]] = []
        var page = 1
        while page <= 4 {
            let url = "https://openapi.youku.com/v2/shows/videos.json?client_id=\(clientId)&package=com.huawei.hwvplayer.youku&ext=show&show_id=\(enc(bestShow))&page=\(page)&count=100"
            guard let pageObj = await getJSON(url), let list = pageObj["videos"] as? [[String: Any]], !list.isEmpty else { break }
            videos.append(contentsOf: list)
            let total = Int(stringValue(pageObj["total"])) ?? videos.count
            if videos.count >= total { break }
            page += 1
        }
        var targetVid = ""
        var fallbackVid = ""
        for (idx, video) in videos.enumerated() {
            let vid = stringValue(video["id"])
            if vid.isEmpty { continue }
            if fallbackVid.isEmpty { fallbackVid = vid }
            let seq = Int(stringValue(video["seq"])) ?? (idx + 1)
            if seq == ep { targetVid = vid; break }
        }
        if targetVid.isEmpty && ep == 1 { targetVid = fallbackVid }
        guard !targetVid.isEmpty else { return [] }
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

    // MARK: 爱奇艺

    private static func fetchIqiyi(title: String, ep: Int) async -> [DanmakuItem] {
        let params: [(String, String)] = [
            ("key", title), ("current_page", "1"), ("mode", "1"), ("source", "input"),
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
        var bestPlayID = ""
        var bestLinkID = ""
        var bestScore = -1
        for tpl in templates {
            var albums: [[String: Any]] = []
            let templateNo = Int(stringValue(tpl["template"])) ?? 0
            if templateNo == 112 {
                albums = tpl["intentAlbumInfos"] as? [[String: Any]] ?? []
            } else if [101, 102, 103].contains(templateNo), let album = tpl["albumInfo"] as? [String: Any] {
                albums = [album]
            }
            for album in albums {
                let channel = stringValue(album["channel"])
                if !(channel.contains("电视剧") || channel.contains("电影") || channel.contains("动漫") || channel.contains("综艺") || channel.contains("纪录片")) { continue }
                let pageUrl = stringValue(album["pageUrl"])
                // 外站播放（如芒果/腾讯独播）爱奇艺没有弹幕，跳过
                if !pageUrl.contains("iqiyi.com") { continue }
                let name = stripTags(stringValue(album["title"]))
                let score = titleScore(candidate: name, wanted: title)
                if score <= bestScore { continue }
                var linkID = ""
                if let range = pageUrl.range(of: "v_"), let end = pageUrl[range.upperBound...].firstIndex(of: ".") {
                    linkID = String(pageUrl[range.upperBound..<end])
                }
                bestScore = score
                bestLinkID = linkID
                bestPlayID = stringValue(album["playQipuId"])
                if bestPlayID.isEmpty { bestPlayID = stringValue(album["qipuId"]) }
            }
        }
        guard bestScore >= 0, !bestPlayID.isEmpty || !bestLinkID.isEmpty else { return [] }
        // 剧集列表（签名接口）
        func decodeTvid(_ raw: String) async -> String? {
            if !raw.isEmpty && raw.allSatisfy({ $0.isNumber }) { return raw }
            guard let obj = await getJSON("https://pcw-api.iq.com/api/decode/\(enc(raw))?platformId=3&modeCode=intl&langCode=sg") else { return nil }
            let decoded = stringValue(obj["data"])
            return (!decoded.isEmpty && decoded.allSatisfy({ $0.isNumber })) ? decoded : nil
        }
        func fetchEpisodes(entityId: String) async -> [(num: Int, tvid: String)] {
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
            var out: [(Int, String)] = []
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
                if tvid.isEmpty || seen.contains(tvid) { return }
                seen.insert(tvid)
                let order = Int(stringValue(epData["album_order"])) ?? 0
                let name = stringValue(epData["short_display_name"]) + stringValue(epData["title"])
                let num = order > 0 ? order : (Int(name.filter { $0.isNumber }) ?? (out.count + 1))
                out.append((num, tvid))
            }
            for block in blocks {
                let bkType = stringValue(block["bk_type"])
                guard let blockData = block["data"] as? [String: Any],
                      let groups = blockData["data"] as? [[String: Any]] else { continue }
                if bkType == "video_list" {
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
        var episodes: [(num: Int, tvid: String)] = []
        var tried = Set<String>()
        for raw in [bestPlayID, bestLinkID] where !raw.isEmpty {
            guard let entityId = await decodeTvid(raw), !tried.contains(entityId) else { continue }
            tried.insert(entityId)
            episodes = await fetchEpisodes(entityId: entityId)
            if !episodes.isEmpty { break }
        }
        var targetTvid = ""
        if let hit = episodes.first(where: { $0.num == ep }) {
            targetTvid = hit.tvid
        } else if ep == 1, let first = episodes.first {
            targetTvid = first.tvid
        } else if episodes.isEmpty, ep == 1 {
            // 剧集接口失败时，playQipuId 本身通常就是第 1 集 tvid
            targetTvid = await decodeTvid(bestPlayID) ?? ""
        }
        guard !targetTvid.isEmpty else { return [] }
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
    /// 返回本地转发地址（过滤后列表）；无广告或任何失败返回 nil，调用方播原地址。
    /// 整体预算约 3 秒，不阻塞起播太久。
    static func filteredPlaylistURL(original: URL, referer: String?,
                                    headers: [String: String]) async -> URL? {
        let deadline = Date().addingTimeInterval(3)
        guard let text = await fetchPlaylist(original, referer: referer,
                                             headers: headers, deadline: deadline)
        else { return nil }
        var mediaText = text
        var mediaBase = original
        if text.contains("#EXT-X-STREAM-INF") {
            // 主列表：选最高码率子列表再过滤
            guard let variant = highestVariant(in: text, base: original),
                  let variantText = await fetchPlaylist(variant, referer: referer,
                                                        headers: headers, deadline: deadline)
            else { return nil }
            mediaText = variantText
            mediaBase = variant
        }
        guard let filtered = filterAds(playlist: mediaText, base: mediaBase) else { return nil }
        return await LocalPlaylistServer.shared.publish(filtered)
    }

    private static func fetchPlaylist(_ url: URL, referer: String?,
                                      headers: [String: String], deadline: Date) async -> String? {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0.3 else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = remaining
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        if let referer = referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        for (key, value) in headers where key.lowercased() != "referer" {
            req.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode < 400,
              data.count < 5_000_000,
              let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U") else { return nil }
        return text
    }

    private static func highestVariant(in text: String, base: URL) -> URL? {
        var best: (bandwidth: Int, url: URL)?
        var pendingBandwidth = 0
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = 0
                if let range = line.range(of: "BANDWIDTH=") {
                    let rest = line[range.upperBound...]
                    pendingBandwidth = Int(rest.prefix(while: { $0.isNumber })) ?? 0
                }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let url = URL(string: line, relativeTo: base)?.absoluteURL,
                   best == nil || pendingBandwidth > (best?.bandwidth ?? 0) {
                    best = (pendingBandwidth, url)
                }
                pendingBandwidth = 0
            }
        }
        return best?.url
    }

    // MARK: 切片解析与广告判定（保守：宁可漏删，不可误删正片）

    private struct Segment {
        var tagLines: [String]      // EXTINF 及其它标签（不含 DISCONTINUITY）
        var duration: Double
        var url: URL
        var discontinuityBefore: Bool
    }

    static func filterAds(playlist text: String, base: URL) -> String? {
        // 直播（无 ENDLIST）不处理
        guard text.contains("#EXT-X-ENDLIST") else { return nil }
        var header: [String] = []
        var segments: [Segment] = []
        var pendingTags: [String] = []
        var pendingDuration: Double?
        var pendingDiscontinuity = false
        var seenSegment = false

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-ENDLIST") { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                    pendingDiscontinuity = true
                } else if line.hasPrefix("#EXTINF:") {
                    let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                    pendingDuration = Double(value)
                    pendingTags.append(line)
                } else if !seenSegment && pendingDuration == nil {
                    header.append(line)
                } else {
                    pendingTags.append(line)
                }
            } else {
                guard let duration = pendingDuration,
                      let url = URL(string: line, relativeTo: base)?.absoluteURL else {
                    return nil // 结构看不懂就放弃过滤
                }
                segments.append(Segment(tagLines: pendingTags, duration: duration, url: url,
                                        discontinuityBefore: pendingDiscontinuity))
                seenSegment = true
                pendingTags = []
                pendingDuration = nil
                pendingDiscontinuity = false
            }
        }
        guard segments.count >= 12 else { return nil }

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
                          "advert", "/promo/", "_promo", "adsegment", "/gg/", "_gg_"]
        let mainGroupShare = Double(groupCounts[mainGroup]) / Double(max(1, segments.count))

        var adIndexes = Set<Int>()
        for (index, segment) in segments.enumerated() {
            var signals = 0
            let differentHost = (segment.url.host ?? "") != mainHost.value && mainHost.share >= 0.7
            if differentHost { signals += 1 }
            if segment.url.deletingLastPathComponent().absoluteString != mainDir.value
                && mainDir.share >= 0.7 { signals += 1 }
            // DISCONTINUITY 包围的小段（赌博广告常见：同域名同目录，只靠这个标记区分）
            let inSmallGroup = discontinuityUsable
                && groupOf[index] != mainGroup
                && groupDurations[groupOf[index]] <= 90
                && groupCounts[groupOf[index]] * 20 <= segments.count * 3
            if inSmallGroup { signals += 1 }
            if median > 0, segment.duration < median * 0.5 || segment.duration > median * 1.8 {
                signals += 1
            }
            if namePattern(segment.url) != mainPattern.value && mainPattern.share >= 0.7 {
                signals += 1
            }
            let path = segment.url.absoluteString.lowercased()
            let keywordHit = adKeywords.contains { path.contains($0) }
            if keywordHit { signals += 1 }
            // 片头/片尾段更激进：广告最常插在开头结尾
            let atEdge = groupOf[index] == 0 || groupOf[index] == groupDurations.count - 1
            // 强信号单判：
            // - 主流域名占比极高时的异域名切片
            // - 主组占绝大多数时，DISCONTINUITY 小段（≤90秒）直接判广告
            // - URL 含广告关键词且不在主组
            let strongHost = differentHost && mainHost.share >= 0.8
            let strongGroup = inSmallGroup && mainGroupShare >= 0.6
            let strongKeyword = keywordHit && groupOf[index] != mainGroup
            let edgeAd = atEdge && discontinuityUsable && groupOf[index] != mainGroup
                && groupDurations[groupOf[index]] <= 120 && signals >= 1
            if signals >= 2 || strongHost || strongGroup || strongKeyword || edgeAd {
                adIndexes.insert(index)
            }
        }
        guard !adIndexes.isEmpty else { return nil }

        // 安全阀：删太多说明判定不可信，放弃过滤
        let totalDuration = segments.reduce(0) { $0 + $1.duration }
        let removedDuration = adIndexes.reduce(0) { $0 + segments[$1].duration }
        let kept = segments.indices.filter { !adIndexes.contains($0) }
        guard kept.count >= 10,
              adIndexes.count * 10 <= segments.count * 3,
              removedDuration <= totalDuration * 0.25 else { return nil }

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
