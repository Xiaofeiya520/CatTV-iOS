import SwiftUI

// MARK: - 弹幕接口占位（二期接入）
// 二期计划：复用 CatTV-iOS 的五平台弹幕抓取 + Panda matcher 集数对集，
// 原生 Canvas overlay 按 AVPlayer.currentTime 驱动渲染，设置面板进播放器。

protocol DanmakuProvider {
    func fetch(title: String, episodeName: String, year: String) async -> [DanmakuItem]
}

struct PlaceholderDanmakuProvider: DanmakuProvider {
    func fetch(title: String, episodeName: String, year: String) async -> [DanmakuItem] { [] }
}

/// 弹幕 overlay 占位视图：二期在这里做轨道分配与绘制
struct DanmakuOverlay: View {
    var items: [DanmakuItem] = []
    var currentTime: Double = 0
    var body: some View { Color.clear.allowsHitTesting(false) }
}
