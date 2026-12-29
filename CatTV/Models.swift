import Foundation

enum SourceType: String, Codable, CaseIterable, Identifiable {
    case cms = "苹果CMS"
    case live = "M3U直播"
    case tvbox = "TVBox配置"
    var id: String { rawValue }
}

struct MediaSource: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var type: SourceType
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
