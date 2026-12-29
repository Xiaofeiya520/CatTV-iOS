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

enum CMSService {
    static func fetch(base: String, page: Int, categoryID: String?, keyword: String?) async throws -> CMSPage {
        var query: [String: String] = ["ac": "detail", "pg": String(page)]
        if let categoryID = categoryID, !categoryID.isEmpty { query["t"] = categoryID }
        if let keyword = keyword, !keyword.isEmpty { query["wd"] = keyword }
        let json = try await request(base: base, query: query)
        return parse(json)
    }

    static func fetchDetail(base: String, id: String) async throws -> VodItem? {
        let json = try await request(base: base, query: ["ac": "detail", "ids": id])
        return parse(json).items.first
    }

    private static func request(base: String, query: [String: String]) async throws -> [String: Any] {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        guard var components = URLComponents(string: trimmed) else { throw ServiceError.badURL }
        var items = components.queryItems ?? []
        for (k, v) in query { items.append(URLQueryItem(name: k, value: v)) }
        components.queryItems = items
        guard let url = components.url else { throw ServiceError.badURL }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: req)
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
                    playURL: stringValue(v["vod_play_url"])
                ))
            }
        }
        let pageCount = Int(stringValue(json["pagecount"])) ?? 1
        return CMSPage(categories: categories, items: items, pageCount: max(pageCount, 1))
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
                    let url = String(trimmed[trimmed.index(after: dollar)...])
                    if url.hasPrefix("http") {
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
        req.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: req)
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
            } else if line.hasPrefix("http") {
                let name = pendingName.isEmpty ? "频道\(channels.count + 1)" : pendingName
                channels.append(LiveChannel(name: name, group: pendingGroup, url: line, logo: pendingLogo))
                pendingName = ""; pendingGroup = "未分组"; pendingLogo = ""
            }
        }
        return channels
    }

    private static func attribute(_ key: String, in line: String) -> String? {
        guard let range = line.range(of: key + "=\"") else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let value = String(rest[rest.startIndex..<end])
        return value.isEmpty ? nil : value
    }
}
