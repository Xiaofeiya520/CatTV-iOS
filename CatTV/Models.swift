import Foundation

enum SourceType: String, Codable, CaseIterable, Identifiable {
    case cms = "苹果CMS"
    case live = "M3U直播"
    case tvbox = "TVBox配置"
    case danmaku = "弹幕源"
    var id: String { rawValue }
}

struct MediaSource: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var type: SourceType
    var enabled: Bool = true

    enum CodingKeys: String, CodingKey { case id, name, url, type, enabled }
    init(id: UUID = UUID(), name: String, url: String, type: SourceType, enabled: Bool = true) {
        self.id = id; self.name = name; self.url = url; self.type = type; self.enabled = enabled
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        type = try c.decodeIfPresent(SourceType.self, forKey: .type) ?? .cms
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

struct CMSCategory: Identifiable, Equatable {
    var id: String
    var name: String
}

struct VodItem: Identifiable, Equatable {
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
    var id: String { name + url }
    var name: String
    var group: String
    var url: String
    var logo: String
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
