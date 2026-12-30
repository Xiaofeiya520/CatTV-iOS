import Foundation

// 内置源已删除（v3.9）：爱看、懂片帝、厂长资源不再内置、不再自动添加，
// 之前自动添加的会在启动时从源列表清理。仅保留兼容桩，旧地址直接报错。

enum PandaBuiltin {
    static let all: [(key: String, name: String)] = []
    static func isDrpy(_ url: String) -> Bool { url.hasPrefix("drpy://") }
    static func key(from url: String) -> String { String(url.dropFirst("drpy://".count)) }
    static func categories(for key: String) -> [CMSCategory] { [] }
}

enum DrpyError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

final class DrpyRuntime {
    static let shared = DrpyRuntime()
    func call(key: String, action: String, input: String = "", page: Int = 1,
              category: String = "", keyword: String = "") async throws -> [String: Any] {
        throw DrpyError.message("内置源已删除")
    }
}
