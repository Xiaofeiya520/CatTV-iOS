import Foundation

enum SourceType: String, Codable, CaseIterable, Identifiable {
    case cms = "苹果CMS"
    case live = "M3U直播"
    case tvbox = "TVBox配置"
    case danmaku = "弹幕源"
    case cloud = "网盘源"
    var id: String { rawValue }
}

struct MediaSource: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var type: SourceType
    var enabled: Bool = true
    var subscriptionID: UUID? = nil   // 所属 JSON 配置订阅分组，nil 为手动添加
    var stale: Bool = false           // 订阅更新后已不在配置中，标记失效
    var note: String = ""             // 网盘类型：webdav/alist/aliyun/quark

    enum CodingKeys: String, CodingKey { case id, name, url, type, enabled, subscriptionID, stale, note }
    init(id: UUID = UUID(), name: String, url: String, type: SourceType, enabled: Bool = true,
         subscriptionID: UUID? = nil, stale: Bool = false, note: String = "") {
        self.id = id; self.name = name; self.url = url; self.type = type; self.enabled = enabled
        self.subscriptionID = subscriptionID; self.stale = stale; self.note = note
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        type = try c.decodeIfPresent(SourceType.self, forKey: .type) ?? .cms
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        subscriptionID = try c.decodeIfPresent(UUID.self, forKey: .subscriptionID)
        stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

/// JSON 配置订阅：一个 TVBox/FongMi JSON 链接对应一个分组，可命名、自动更新
struct SourceSubscription: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var url: String                 // 空字符串表示粘贴 JSON 文本导入，不可自动更新
    var autoUpdate: Bool = true
    var lastUpdated: Date? = nil
    var lastError: String? = nil
    var siteCount: Int = 0
    var skipped: Int = 0
}

struct CMSCategory: Identifiable, Equatable, Codable {
    var id: String
    var name: String
}

struct VodItem: Identifiable, Equatable, Codable {
    var id: String
    var name: String
    var pic: String
    var remarks: String
    var year: String
    var area: String
    var actor: String
    var director: String
    var content: String
    var typeName: String
    var playFrom: String
    var playURL: String
    var score: String = ""
    var lang: String = ""
    var duration: String = ""
    var sourceName: String = ""
    var sourceURL: String = ""
}

struct Episode: Identifiable, Equatable {
    var id: String { name + url }
    var name: String
    var url: String
}

struct PlayGroup: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var episodes: [Episode]
}

struct LiveChannel: Identifiable, Equatable {
    var id: String { group + "|" + name }
    var name: String
    var group: String
    var url: String
    var logo: String
    var urls: [String] = []
    var allURLs: [String] { urls.isEmpty ? [url] : urls }
}

struct WatchRecord: Identifiable, Codable, Equatable {
    var id: String
    var vodID: String
    var name: String
    var pic: String
    var remarks: String
    var episodeName: String
    var episodeURL: String
    var sourceName: String
    var sourceURL: String
    var position: Double
    var duration: Double
    var updatedAt: Date
}

struct FavoriteItem: Identifiable, Codable, Equatable {
    var id: String
    var vodID: String
    var name: String
    var pic: String
    var remarks: String
    var year: String
    var typeName: String
    var sourceName: String
    var sourceURL: String
    var addedAt: Date
}

struct DanmakuItem: Identifiable, Equatable {
    var id = UUID()
    var time: Double
    var text: String
    var color: UInt32 = 0xFFFFFF
    var mode: Int = 1
}
