import SwiftUI
import AVFoundation
import UIKit
import UniformTypeIdentifiers
import Speech
import ImageIO

// MARK: - 通用请求头 / 测速

enum Net {
    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    static func request(_ url: URL, method: String = "GET", timeout: Double = 15) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let host = url.host { req.setValue("https://\(host)/", forHTTPHeaderField: "Referer") }
        req.timeoutInterval = timeout
        return req
    }
    /// 测速：请求 m3u8 清单计时，返回毫秒；失败 nil
    static func speedMs(urlString: String, timeout: Double = 10) async -> Int? {
        guard let url = URL(string: urlString) else { return nil }
        let start = Date()
        guard let (data, response) = try? await URLSession.shared.data(for: request(url, timeout: timeout)),
              let http = response as? HTTPURLResponse, http.statusCode < 400, !data.isEmpty else { return nil }
        return max(1, Int(Date().timeIntervalSince(start) * 1000))
    }
}

// MARK: - 字幕（srt/ass/vtt）

struct SubtitleCue: Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
}

enum SubtitleService {
    static func load(urlString: String) async -> [SubtitleCue] {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return [] }
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            return parse(text)
        }
        guard let (data, _) = try? await URLSession.shared.data(for: Net.request(url)) else { return [] }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return parse(text)
    }

    static func parse(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.contains("[Events]") { // ASS
            for line in normalized.components(separatedBy: "\n") where line.hasPrefix("Dialogue:") {
                let parts = line.dropFirst("Dialogue:".count).split(separator: ",", maxSplits: 9)
                guard parts.count >= 10 else { continue }
                let start = assTime(String(parts[1])), end = assTime(String(parts[2]))
                var body = String(parts[9])
                body = body.replacingOccurrences(of: "\\N", with: "\n")
                while let a = body.range(of: "{"), let b = body.range(of: "}", range: a.upperBound..<body.endIndex) {
                    body.removeSubrange(a.lowerBound..<b.upperBound)
                }
                if !body.trimmingCharacters(in: .whitespaces).isEmpty {
                    cues.append(SubtitleCue(start: start, end: end, text: body))
                }
            }
            return cues.sorted { $0.start < $1.start }
        }
        // SRT / VTT
        let blocks = normalized.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let timeLine = lines.first(where: { $0.contains("-->") }) else { continue }
            let sides = timeLine.components(separatedBy: "-->")
            guard sides.count == 2 else { continue }
            let start = srtTime(sides[0]), end = srtTime(sides[1])
            let bodyLines = lines.filter { !$0.contains("-->") && Int($0) == nil && $0 != "WEBVTT" }
            let body = bodyLines.joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            if !body.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: body)) }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func srtTime(_ raw: String) -> Double {
        let t = raw.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " ").first ?? ""
        let parts = t.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        var total = 0.0
        for part in parts { total = total * 60 + (Double(part) ?? 0) }
        return total
    }
    private static func assTime(_ raw: String) -> Double { srtTime(raw) }
}

// MARK: - 搜索历史 / 热词

enum SearchMemory {
    static var history: [String] {
        get { UserDefaults.standard.stringArray(forKey: "cattv.search.history") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "cattv.search.history") }
    }
    static func add(_ keyword: String) {
        let k = keyword.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return }
        var list = history.filter { $0 != k }
        list.insert(k, at: 0)
        history = Array(list.prefix(20))
    }
    static func clear() { history = [] }
    static let hotWords = ["热播剧", "电影", "动漫", "综艺", "纪录片", "国产剧", "美剧", "韩剧", "日剧", "短剧"]
}

// MARK: - 豆瓣榜单（公开接口，失败降级为空，不编造）

struct DoubanItem: Identifiable {
    var id: String
    var title: String
    var rate: String
    var cover: String
}

enum DoubanService {
    static func hot(type: String) async -> [DoubanItem] {
        // type: movie / tv
        let urlString = "https://movie.douban.com/j/search_subjects?type=\(type)&tag=%E7%83%AD%E9%97%A8&sort=recommend&page_limit=20&page_start=0"
        guard let url = URL(string: urlString) else { return [] }
        var req = Net.request(url, timeout: 12)
        req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let subjects = obj["subjects"] as? [[String: Any]] else { return [] }
        return subjects.map {
            DoubanItem(id: ($0["id"] as? String) ?? UUID().uuidString,
                       title: ($0["title"] as? String) ?? "",
                       rate: ($0["rate"] as? String) ?? "",
                       cover: ($0["cover"] as? String) ?? "")
        }.filter { !$0.title.isEmpty }
    }
}


// MARK: - 演员头像（豆瓣影人优先，维基百科兜底；TMDB 需 API Key 不内置）
// 按演员名拉头像地址，成功地址持久缓存，失败本会话内不再重复请求；
// 拉不到时界面显示首字圆圈，不编造头像。

enum ActorAvatarService {
    private static let defaultsKey = "cattv.actorAvatars.v1"
    private static let memory = NSCache<NSString, NSString>()
    private static let lock = NSLock()

    static func cleanName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for open in ["（", "("] {
            if let idx = name.firstIndex(of: Character(open)) {
                name = String(name[name.startIndex..<idx])
            }
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.hasSuffix("等") { name = String(name.dropLast()) }
        return name.trimmingCharacters(in: .whitespaces)
    }

    static func avatarURL(name rawName: String) async -> String? {
        let name = cleanName(rawName)
        guard name.count >= 2 else { return nil }
        if let hit = memory.object(forKey: name as NSString) {
            return hit.length == 0 ? nil : (hit as String)
        }
        lock.lock()
        let stored = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        lock.unlock()
        if let url = stored[name], !url.isEmpty {
            memory.setObject(url as NSString, forKey: name as NSString)
            return url
        }
        var found = await doubanAvatar(name: name)
        if found == nil { found = await wikipediaAvatar(name: name) }
        if let url = found {
            memory.setObject(url as NSString, forKey: name as NSString)
            lock.lock()
            var dict = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
            if dict.count > 600 { dict.removeAll() }
            dict[name] = url
            UserDefaults.standard.set(dict, forKey: defaultsKey)
            lock.unlock()
            return url
        }
        memory.setObject("" as NSString, forKey: name as NSString)
        return nil
    }

    /// 豆瓣搜索联想接口：影人结果带头像图，只认姓名完全一致的影人
    private static func doubanAvatar(name: String) async -> String? {
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string: "https://movie.douban.com/j/subject_suggest?q=\(q)") else { return nil }
        var req = Net.request(url, timeout: 10)
        req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await FastNet.session.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for item in list {
            let type = (item["type"] as? String) ?? ""
            let title = ((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let img = (item["img"] as? String) ?? ""
            guard type == "celebrity", title == name, img.hasPrefix("http") else { continue }
            // personage/celebrity 的 m 图升级 l 图更清晰，失败时 PosterCache 回退原图逻辑不适用，
            // 故只升级 personage（实测存在），celebrity 保持 m 图
            if img.contains("/personage/m/") {
                return img.replacingOccurrences(of: "/personage/m/", with: "/personage/l/")
            }
            return img
        }
        return nil
    }

    /// 维基百科兜底：中文站按名搜索，只认标题与姓名一致且带缩略图的条目
    private static func wikipediaAvatar(name: String) async -> String? {
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let urlString = "https://zh.wikipedia.org/w/api.php?action=query&format=json&prop=pageimages&piprop=thumbnail&pithumbsize=240&generator=search&gsrsearch=\(q)&gsrlimit=5"
        guard let url = URL(string: urlString) else { return nil }
        let req = Net.request(url, timeout: 10)
        guard let (data, response) = try? await FastNet.session.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = obj["query"] as? [String: Any],
              let pages = query["pages"] as? [String: [String: Any]] else { return nil }
        let sorted = pages.values.sorted {
            (($0["index"] as? NSNumber)?.intValue ?? 99) < (($1["index"] as? NSNumber)?.intValue ?? 99)
        }
        for page in sorted {
            let title = (page["title"] as? String) ?? ""
            guard title == name || title.hasPrefix(name + " "),
                  let thumb = page["thumbnail"] as? [String: Any],
                  let source = thumb["source"] as? String, source.hasPrefix("http") else { continue }
            return source
        }
        return nil
    }
}

// MARK: - 网盘源（WebDAV / Alist 完整；阿里/夸克分享链接解析）

struct CloudFile: Identifiable {
    var id: String { path }
    var name: String
    var path: String
    var isDir: Bool
    var url: String = ""
    var size: Int64 = 0
}

enum CloudService {
    static func test(_ source: MediaSource) async -> Bool {
        let files = await list(source: source, path: "/")
        return !files.isEmpty
    }

    static func list(source: MediaSource, path: String) async -> [CloudFile] {
        switch source.note {
        case "alist": return await listAlist(base: source.url, path: path)
        case "webdav": return await listWebDAV(base: source.url, path: path)
        case "aliyun", "quark": return await listShare(source: source)
        default: return await listWebDAV(base: source.url, path: path)
        }
    }

    // Alist: POST /api/fs/list {path,password}
    private static func listAlist(base: String, path: String) async -> [CloudFile] {
        var root = base.trimmingCharacters(in: .whitespaces)
        while root.hasSuffix("/") { root.removeLast() }
        guard let url = URL(string: root + "/api/fs/list") else { return [] }
        var req = Net.request(url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "password": "", "page": 1, "per_page": 0, "refresh": false])
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any],
              let content = dataObj["content"] as? [[String: Any]] else { return [] }
        return content.map { item in
            let name = (item["name"] as? String) ?? ""
            let isDir = (item["is_dir"] as? Bool) ?? false
            let childPath = (path.hasSuffix("/") ? path : path + "/") + name
            // Alist 直链: /d/<path>
            let encoded = childPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? childPath
            return CloudFile(name: name, path: childPath, isDir: isDir,
                             url: isDir ? "" : root + "/d" + encoded,
                             size: (item["size"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    // WebDAV: PROPFIND Depth:1，地址可带 user:pass@host 形式凭据
    private static func listWebDAV(base: String, path: String) async -> [CloudFile] {
        var root = base.trimmingCharacters(in: .whitespaces)
        while root.hasSuffix("/") { root.removeLast() }
        let full = root + (path == "/" ? "" : path)
        guard let url = URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? full) else { return [] }
        var req = Net.request(url, method: "PROPFIND")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("<?xml version=\"1.0\"?><propfind xmlns=\"DAV:\"><prop><displayname/><resourcetype/><getcontentlength/></prop></propfind>".utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode < 400,
              let text = String(data: data, encoding: .utf8) else { return [] }
        var files: [CloudFile] = []
        let blocks = text.components(separatedBy: "<D:response>").dropFirst()
        for block in blocks {
            guard let href = xmlValue("D:href", in: block) ?? xmlValue("href", in: block) else { continue }
            let decoded = href.removingPercentEncoding ?? href
            let isDir = block.contains("<D:collection") || block.contains("<collection")
            let name = xmlValue("D:displayname", in: block) ?? xmlValue("displayname", in: block)
                ?? decoded.split(separator: "/").last.map(String.init) ?? decoded
            if name.isEmpty { continue }
            // 跳过目录自身
            let selfPath = path == "/" ? "" : path
            if decoded.hasSuffix(selfPath + "/") && files.isEmpty && isDir { continue }
            let fileURL = decoded.hasPrefix("http") ? decoded : root + (decoded.hasPrefix("/") ? decoded : "/" + decoded)
            files.append(CloudFile(name: name, path: decoded, isDir: isDir, url: isDir ? "" : fileURL))
        }
        return files
    }

    private static func xmlValue(_ tag: String, in text: String) -> String? {
        guard let a = text.range(of: "<\(tag)>"), let b = text.range(of: "</\(tag)>", range: a.upperBound..<text.endIndex) else { return nil }
        let v = String(text[a.upperBound..<b.lowerBound])
        return v.isEmpty ? nil : v
    }

    /// 阿里云盘/夸克：需账号登录授权，App 内无法代登录。
    /// 这里只做公开分享链接解析的可行部分：提取分享 ID 并提示限制，不假装已登录。
    private static func listShare(source: MediaSource) async -> [CloudFile] {
        return []
    }

    static func shareInfo(_ source: MediaSource) -> String {
        let kind = source.note == "quark" ? "夸克网盘" : "阿里云盘"
        return "\(kind)需要账号登录授权，CatTV 不能代你登录。已保存分享链接：\(source.url)。建议把文件转存后通过 WebDAV/Alist 挂载播放，或在官方 App 打开分享。"
    }
}

// MARK: - 语音搜索

final class VoiceSearcher: NSObject, ObservableObject {
    @Published var text = ""
    @Published var listening = false
    @Published var errorText: String?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()

    func toggle(onFinish: @escaping (String) -> Void) {
        if listening { stop(); onFinish(text); return }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard status == .authorized else { self?.errorText = "未授权语音识别"; return }
                self?.start()
            }
        }
    }
    private func start() {
        guard let recognizer = recognizer, recognizer.isAvailable else { errorText = "语音识别不可用"; return }
        try? AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement, options: .duckOthers)
        try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
        request = SFSpeechAudioBufferRecognitionRequest()
        request?.shouldReportPartialResults = true
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)
        }
        engine.prepare()
        do { try engine.start() } catch { errorText = "麦克风启动失败"; return }
        guard let request = request else { errorText = "语音识别不可用"; return }
        listening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            if let result = result { self?.text = result.bestTranscription.formattedString }
        }
    }
    func stop() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        listening = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }
}
