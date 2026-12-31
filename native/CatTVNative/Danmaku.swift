import SwiftUI
import AVFoundation

// MARK: - 弹幕（二期：原生 Canvas 渲染）
// 抓取在 DanmakuService.swift（五平台 + Panda matcher + 弹弹play 用户源，
// 复用旧版）。这里负责：按旧版优先级加载、轨道分配、Canvas 绘制、设置面板。
// 位置是播放时间的纯函数（x 由 AVPlayer.currentTime 推导），所以 seek
// 前后弹幕自动重置、暂停即冻结、倍速自动跟随，不维护在屏状态机。
// 设置键与旧版一致：cattv.danmaku.fontSize/opacity/area/speed/colorMode/
// blockWords；开关旧版未持久化，native 新增 cattv.danmaku.enabled。

// MARK: 加载（优先级照旧版 PlayerController.loadDanmaku）

@MainActor
final class DanmakuLoader: ObservableObject {
    @Published private(set) var items: [DanmakuItem] = []
    @Published private(set) var status = ""
    /// items 每次替换递增，供 overlay 布局缓存判脏（免得哈希几千条）
    @Published private(set) var version = 0
    private var generation = 0
    private var task: Task<Void, Never>?

    /// year/typeName/episodeIndex(1 起)/episodeCount 供五平台对集区分
    /// 同名不同年、电影与剧集、综艺期数（集名解析不出集号时用集序号兜底）
    func load(sources: [MediaSource], title: String, episode: String,
              year: String = "", typeName: String = "",
              episodeIndex: Int = 0, episodeCount: Int = 0) {
        generation += 1
        let gen = generation
        task?.cancel()
        items = []
        version += 1
        status = "弹幕加载中…"
        task = Task { [weak self] in
            // 五大平台弹幕优先，无结果再走用户添加的弹幕源；
            // generation 校验：切集后上一集的慢请求回来不能覆盖当前集
            let platformItems = await PlatformDanmakuService.fetch(
                title: title, episode: episode, year: year, typeName: typeName,
                episodeIndex: episodeIndex, episodeCount: episodeCount)
            guard let self = self, gen == self.generation, !Task.isCancelled else { return }
            // 平台弹幕太少（错集/短片/兜底源）时不直接用，继续比用户源和兜底源取多的
            var bestItems = platformItems
            if bestItems.count < 300 {
                for source in sources {
                    let fetched = await DanmakuService.fetch(
                        base: source.url, title: title, episode: episode)
                    if fetched.count > bestItems.count { bestItems = fetched }
                    if bestItems.count >= 300 { break }
                }
            }
            // 最后兜底：内置弹弹play兼容源（旧版实测通）
            if bestItems.count < 300 {
                let fallback = await DanmakuService.fetch(
                    base: "https://danmaku-api.152468.xyz", title: title, episode: episode)
                if fallback.count > bestItems.count { bestItems = fallback }
            }
            guard gen == self.generation, !Task.isCancelled else { return }
            self.items = bestItems
            self.version += 1
            self.status = bestItems.isEmpty ? "未找到弹幕" : "弹幕 \(bestItems.count) 条"
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }
}

// MARK: 轨道分配

struct PlacedDanmaku {
    enum Kind { case scroll, top, bottom }
    var item: DanmakuItem
    var kind: Kind
    /// 实际入场时刻（轨道忙时可比 item.time 延后，超限则整条丢弃防卡）
    var start: Double
    var lane: Int
    var width: CGFloat
}

enum DanmakuLayout {
    /// 滚动弹幕最长延后入场秒数，超过丢弃（高密度段防重叠/防卡）
    static let maxDelay = 2.5
    /// 同屏绘制上限
    static let maxOnScreen = 120

    static func laneHeight(fontSize: Double) -> CGFloat {
        max(22, CGFloat(fontSize) * 1.4 + 4)
    }

    static func fixedDuration(speed: Double) -> Double {
        max(3, speed / 2)
    }

    /// 估算文本宽（全角 1em、半角 0.58em），略保守避免尾巴重叠
    static func textWidth(_ text: String, fontSize: Double) -> CGFloat {
        var units = 0.0
        for scalar in text.unicodeScalars {
            if scalar.value > 0x2E7F { units += 1.0 }
            else if scalar == " " { units += 0.35 }
            else { units += 0.58 }
        }
        return CGFloat(units * fontSize) + 4
    }

    static func assign(items: [DanmakuItem], size: CGSize, fontSize: Double,
                       area: Double, speed: Double, blockWords: String) -> [PlacedDanmaku] {
        guard size.width > 50, size.height > 50, !items.isEmpty else { return [] }
        let blocked = blockWords.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let lanes = max(1, min(28, Int(size.height * CGFloat(area) / laneHeight(fontSize: fontSize))))
        let duration = max(4, speed)
        let fixed = fixedDuration(speed: speed)
        // 每条滚动轨道最后一条的入场时刻与宽度；顶部/底部轨道的释放时刻
        var scrollTail = [(start: Double, width: CGFloat)?](repeating: nil, count: lanes)
        var topFreeAt = [Double](repeating: -1, count: lanes)
        var bottomFreeAt = [Double](repeating: -1, count: lanes)
        var placed: [PlacedDanmaku] = []
        placed.reserveCapacity(items.count)

        for item in items {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || item.time < 0 { continue }
            if blocked.contains(where: { text.contains($0) }) { continue }
            let trimmed = text.count > 80 ? String(text.prefix(80)) : text
            let width = textWidth(trimmed, fontSize: fontSize)
            let clean = DanmakuItem(time: item.time, text: trimmed,
                                    color: item.color, mode: item.mode)
            switch item.mode {
            case 5: // 顶部
                if let lane = topFreeAt.firstIndex(where: { $0 <= item.time }) {
                    topFreeAt[lane] = item.time + fixed
                    placed.append(PlacedDanmaku(item: clean, kind: .top,
                                                start: item.time, lane: lane, width: width))
                }
            case 4: // 底部
                if let lane = bottomFreeAt.firstIndex(where: { $0 <= item.time }) {
                    bottomFreeAt[lane] = item.time + fixed
                    placed.append(PlacedDanmaku(item: clean, kind: .bottom,
                                                start: item.time, lane: lane, width: width))
                }
            case 7, 8, 9: // 高级弹幕/代码弹幕：原生层不支持，跳过
                continue
            default: // 滚动（1/2/3/6 及未知模式）
                var bestLane = 0
                var bestStart = Double.greatestFiniteMagnitude
                for lane in 0..<lanes {
                    let required: Double
                    if let tail = scrollTail[lane] {
                        required = requiredStart(after: tail, width: width,
                                                 screenWidth: size.width, duration: duration)
                    } else {
                        required = item.time
                    }
                    if required < bestStart {
                        bestStart = required
                        bestLane = lane
                        if required <= item.time { break }
                    }
                }
                let start = max(item.time, bestStart)
                guard start <= item.time + maxDelay else { continue }
                scrollTail[bestLane] = (start: start, width: width)
                placed.append(PlacedDanmaku(item: clean, kind: .scroll,
                                            start: start, lane: bestLane, width: width))
            }
        }
        // 延后入场会打乱少量顺序，绘制时按 start 二分定位窗口
        return placed.sorted { $0.start < $1.start }
    }

    /// 同轨道下一条最早入场时刻：前条尾巴完全进入屏幕，且后条更快时
    /// 在前条离场前不追尾（滚动时长固定，长文本速度更快）
    private static func requiredStart(after tail: (start: Double, width: CGFloat),
                                      width: CGFloat, screenWidth: CGFloat,
                                      duration: Double) -> Double {
        let w = Double(screenWidth)
        let tailWidth = Double(tail.width)
        let gap = 24.0
        let entry = tail.start + duration * (tailWidth + gap) / (w + tailWidth)
        let catchUp = tail.start + duration - duration * (w - gap) / (w + Double(width))
        return max(entry, catchUp)
    }
}

/// 布局缓存：items 版本/字号/区域/速度/屏蔽词/画面尺寸任一变化才重排，
/// 旋转、iPhone↔iPad 尺寸变化自动重排；每帧绘制只读缓存。
final class DanmakuLayoutCache: ObservableObject {
    private struct Key: Equatable {
        var version: Int
        var fontSize: Double
        var area: Double
        var speed: Double
        var blockWords: String
        var width: Int
        var height: Int
    }
    private var key: Key?
    private var cached: [PlacedDanmaku] = []

    func placed(items: [DanmakuItem], version: Int, size: CGSize, fontSize: Double,
                area: Double, speed: Double, blockWords: String) -> [PlacedDanmaku] {
        let newKey = Key(version: version, fontSize: fontSize, area: area, speed: speed,
                         blockWords: blockWords,
                         width: Int(size.width), height: Int(size.height))
        if newKey != key {
            key = newKey
            cached = DanmakuLayout.assign(items: items, size: size, fontSize: fontSize,
                                          area: area, speed: speed, blockWords: blockWords)
        }
        return cached
    }
}

// MARK: Overlay 渲染

struct DanmakuOverlay: View {
    var items: [DanmakuItem]
    var version: Int
    var player: AVPlayer
    var isPlaying: Bool
    /// 暂停/seek 时的时刻（controller.current），保证暂停拖动进度弹幕跟随
    var pausedTime: Double

    @AppStorage("cattv.danmaku.enabled") private var enabled = true
    @AppStorage("cattv.danmaku.fontSize") private var fontSize = 15.0
    @AppStorage("cattv.danmaku.opacity") private var opacity = 1.0
    @AppStorage("cattv.danmaku.area") private var area = 0.5
    @AppStorage("cattv.danmaku.speed") private var speed = 8.0
    @AppStorage("cattv.danmaku.colorMode") private var colorMode = "original"
    @AppStorage("cattv.danmaku.blockWords") private var blockWords = ""
    @StateObject private var cache = DanmakuLayoutCache()

    var body: some View {
        GeometryReader { geo in
            let placed = enabled
                ? cache.placed(items: items, version: version, size: geo.size,
                               fontSize: fontSize, area: area, speed: speed,
                               blockWords: blockWords)
                : []
            TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                    paused: !enabled || !isPlaying)) { _ in
                Canvas { context, size in
                    guard enabled else { return }
                    draw(context: context, size: size, placed: placed, now: now)
                }
            }
            // 暂停时 TimelineView 不 tick，靠 id 变化强制按 pausedTime 重绘（seek 重置）
            .id(isPlaying ? "live" : "paused-\(Int(pausedTime * 10))")
        }
        .allowsHitTesting(false)
        .clipped()
    }

    private var now: Double {
        if isPlaying {
            let t = player.currentTime().seconds
            if t.isFinite && t >= 0 { return t }
        }
        return pausedTime
    }

    private func draw(context: GraphicsContext, size: CGSize,
                      placed: [PlacedDanmaku], now: Double) {
        let duration = max(4, speed)
        let fixed = DanmakuLayout.fixedDuration(speed: speed)
        let laneHeight = DanmakuLayout.laneHeight(fontSize: fontSize)
        // 二分定位当前时刻，只画最近一个滚动时长窗口内的弹幕
        var lo = 0, hi = placed.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if placed[mid].start <= now { lo = mid + 1 } else { hi = mid }
        }
        var visible: [PlacedDanmaku] = []
        var index = lo - 1
        while index >= 0 {
            let p = placed[index]
            index -= 1
            if now - p.start >= duration { break }
            let life = p.kind == .scroll ? duration : fixed
            if now - p.start < life { visible.append(p) }
            if visible.count >= DanmakuLayout.maxOnScreen { break }
        }
        var ctx = context
        ctx.opacity = opacity
        // 旧的先画，新的压在上面
        for p in visible.reversed() {
            let x: CGFloat
            let y: CGFloat
            switch p.kind {
            case .scroll:
                let progress = (now - p.start) / duration
                x = size.width - CGFloat(progress) * (size.width + p.width)
                y = 8 + CGFloat(p.lane) * laneHeight
            case .top:
                x = max(0, (size.width - p.width) / 2)
                y = 8 + CGFloat(p.lane) * laneHeight
            case .bottom:
                x = max(0, (size.width - p.width) / 2)
                y = size.height - 8 - CGFloat(p.lane + 1) * laneHeight
            }
            // Canvas 的 draw 只接受 Text，.shadow 会变成 some View 编译不过；
            // 改为先画一层黑色偏移文字当描边/阴影，再画正文
            ctx.draw(
                Text(p.item.text)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundColor(.black.opacity(0.7)),
                at: CGPoint(x: x + 1, y: y + 1), anchor: .topLeading)
            ctx.draw(
                Text(p.item.text)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundColor(color(p.item)),
                at: CGPoint(x: x, y: y), anchor: .topLeading)
        }
    }

    private func color(_ item: DanmakuItem) -> Color {
        if colorMode == "white" { return .white }
        var value = item.color
        if colorMode == "colorful" && (value == 0xFFFFFF || value == 0) {
            let palette: [UInt32] = [0xFF6B9D, 0xFFD93D, 0x6BCBFF, 0x95E06C, 0xC39BFF, 0xFF9F68]
            // 稳定哈希（hashValue 每启动随机，颜色会变）
            let hash = item.text.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
            value = palette[hash % palette.count]
        }
        if value == 0 { value = 0xFFFFFF }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

// MARK: 设置面板（播放器内，选项与旧版抽屉一致）

struct DanmakuSettingsPanel: View {
    var status: String
    var currentTitle: String
    var onClose: () -> Void
    /// 改片名重新匹配（传当前片名即重新加载）
    var onRematch: (String) -> Void

    @AppStorage("cattv.danmaku.enabled") private var enabled = true
    @AppStorage("cattv.danmaku.fontSize") private var fontSize = 15.0
    @AppStorage("cattv.danmaku.opacity") private var opacity = 1.0
    @AppStorage("cattv.danmaku.area") private var area = 0.5
    @AppStorage("cattv.danmaku.speed") private var speed = 8.0
    @AppStorage("cattv.danmaku.colorMode") private var colorMode = "original"
    @AppStorage("cattv.danmaku.blockWords") private var blockWords = ""
    @State private var blockWordInput = ""
    @State private var matchTitleInput: String

    init(status: String, currentTitle: String,
         onClose: @escaping () -> Void, onRematch: @escaping (String) -> Void) {
        self.status = status
        self.currentTitle = currentTitle
        self.onClose = onClose
        self.onRematch = onRematch
        _matchTitleInput = State(initialValue: currentTitle)
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                Color.black.opacity(0.35).onTapGesture { onClose() }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text("弹幕设置").font(.headline).foregroundColor(.white)
                        if !status.isEmpty {
                            Text(status).font(.caption)
                                .foregroundColor(.white.opacity(0.55)).lineLimit(1)
                        }
                        Spacer()
                        Button { onClose() } label: {
                            Image(systemName: "xmark").foregroundColor(.white)
                                .frame(width: 32, height: 32).glass(cornerRadius: 16)
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("弹幕开关").font(.subheadline).foregroundColor(.white)
                                Spacer()
                                Toggle("", isOn: $enabled)
                                    .labelsHidden().tint(Theme.accent)
                            }
                            HStack(spacing: 10) {
                                Text("不透明度").font(.subheadline).foregroundColor(.white)
                                    .fixedSize(horizontal: true, vertical: false)
                                Slider(value: $opacity, in: 0.2...1, step: 0.05)
                                    .tint(Theme.accent)
                                Text("\(Int(opacity * 100))%")
                                    .font(.caption).foregroundColor(.white.opacity(0.7))
                                    .frame(width: 40, alignment: .trailing)
                            }
                            optionRow(label: "字号",
                                      options: [16, 20, 22, 26, 30].map { (Double($0), "\($0)") },
                                      selected: { abs(fontSize - $0) < 0.5 },
                                      pick: { fontSize = $0 })
                            optionRow(label: "显示区域",
                                      options: [(0.25, "1/4 屏"), (0.5, "半屏"),
                                                (0.75, "3/4 屏"), (1.0, "全屏")],
                                      selected: { abs(area - $0) < 0.03 },
                                      pick: { area = $0 })
                            // speed 存的是滚动时长（秒，默认 8）：倍速 = 8 / 时长
                            optionRow(label: "滚动速度",
                                      options: [0.75, 1.0, 1.25, 1.5].map {
                                          (8.0 / $0, $0 == 1 ? "1x" : "\($0)x")
                                      },
                                      selected: { abs(speed - $0) < 0.05 },
                                      pick: { speed = $0 })
                            HStack(spacing: 8) {
                                Text("弹幕颜色").font(.subheadline).foregroundColor(.white)
                                    .fixedSize(horizontal: true, vertical: false)
                                ForEach([("colorful", "全彩"), ("original", "原色"),
                                         ("white", "纯白")], id: \.0) { mode, name in
                                    chip(name, selected: colorMode == mode) {
                                        colorMode = mode
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("屏蔽词").font(.subheadline).foregroundColor(.white)
                                HStack(spacing: 8) {
                                    textField("多个词用逗号分隔", text: $blockWordInput)
                                    chip("添加", selected: false) { addBlockWords() }
                                }
                                if !blockWordList.isEmpty {
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)],
                                              alignment: .leading, spacing: 8) {
                                        ForEach(blockWordList, id: \.self) { word in
                                            Button { removeBlockWord(word) } label: {
                                                HStack(spacing: 4) {
                                                    Text(word).lineLimit(1)
                                                    Image(systemName: "xmark").font(.caption2)
                                                }
                                                .font(.caption).foregroundColor(.white)
                                                .padding(.horizontal, 10).padding(.vertical, 6)
                                                .background(Color.white.opacity(0.14))
                                                .cornerRadius(14)
                                            }
                                        }
                                    }
                                }
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("片名匹配").font(.subheadline).foregroundColor(.white)
                                HStack(spacing: 8) {
                                    textField("片名", text: $matchTitleInput)
                                    chip("匹配", selected: true) { rematch() }
                                }
                                Text("匹配不到弹幕时改片名重试，按当前集匹配")
                                    .font(.caption2).foregroundColor(.white.opacity(0.5))
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 20)
                    }
                }
                .frame(width: min(360, geo.size.width * 0.85))
                .background(.ultraThinMaterial)
            }
        }
        .ignoresSafeArea()
    }

    private func optionRow(label: String, options: [(Double, String)],
                           selected: @escaping (Double) -> Bool,
                           pick: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.subheadline).foregroundColor(.white)
                .fixedSize(horizontal: true, vertical: false)
            ForEach(options, id: \.0) { value, name in
                chip(name, selected: selected(value)) { pick(value) }
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ text: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.caption)
                .foregroundColor(selected ? .black : .white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(selected ? Theme.accent : Color.white.opacity(0.14))
                .cornerRadius(14)
        }
    }

    private func textField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .font(.subheadline).foregroundColor(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.white.opacity(0.12)).cornerRadius(10)
            .disableAutocorrection(true)
    }

    private var blockWordList: [String] {
        blockWords.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func addBlockWords() {
        let added = blockWordInput
            .components(separatedBy: CharacterSet(charactersIn: ",，"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !added.isEmpty else { return }
        var list = blockWordList
        for word in added where !list.contains(word) { list.append(word) }
        blockWords = list.joined(separator: ",")
        blockWordInput = ""
    }

    private func removeBlockWord(_ word: String) {
        blockWords = blockWordList.filter { $0 != word }.joined(separator: ",")
    }

    private func rematch() {
        let name = matchTitleInput.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        enabled = true
        onRematch(name)
    }
}
