import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer
import UIKit
import WebKit

// MARK: - 网页播放器（照 PandaTv 项目播放器做：WKWebView + HTML5 video + Panda 式控件）
//
// PandaTv 的播放器是网页播放器（React + <video>，iOS 上走原生 HLS）。
// CatTV v2.2 改用同样的路线：WKWebView 内嵌播放页，控件布局照 Panda 参考图：
// 左上返回+片名集数、右上投屏、底部进度条/暂停/时间、右下倍速/线路/弹幕/全屏，
// 线路抽屉仍是原生右侧抽屉。进度/结束/错误经 JS 桥回传 Swift。

final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

final class PlayerController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published var isPlaying = false
    @Published var current: Double = 0
    var currentUpdatedAt = Date()
    @Published var duration: Double = 0
    @Published var rate: Float = 1.0
    @Published var danmakuOn = true
    @Published var controlsVisible = true
    @Published var danmakuItems: [DanmakuItem] = []
    @Published var danmakuStatus = ""
    private var danmakuGeneration = 0
    @Published var errorText: String?
    @Published var isLoading = false
    @Published var subtitleOn = true
    @Published var subtitles: [SubtitleCue] = []
    var onFailure: ((String) -> Void)?
    var onEnded: (() -> Void)?
    var onProgress: ((Double, Double) -> Void)?
    var onBackRequest: (() -> Void)?
    var onLinesRequest: (() -> Void)?
    var onFullscreenRequest: (() -> Void)?
    var onEpisodesRequest: (() -> Void)?
    var onDanmakuToggle: ((Bool) -> Void)?
    var onDanmakuSettingsRequest: (() -> Void)?
    var title: String = ""
    var showBack: Bool = false
    var showLines: Bool = false

    private var failureFired = false
    private var endedFired = false
    private var triedWithoutReferer = false
    private var loadGeneration = 0
    private var lastResolvedURLString = ""
    private var usedFilteredPlaylist = false
    private var triedOriginalAfterFilter = false
    private var lastURLString = ""
    private var lastResumeAt: Double = 0
    private var lastHeaders: [String: String] = [:]
    private var watchdog: DispatchWorkItem?
    private var stopped = false
    private var pageReady = false
    private var pendingLoad: (() -> Void)?

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakScriptHandler(self), name: "player")
        let view = WKWebView(frame: .zero, configuration: config)
        view.backgroundColor = .black
        view.isOpaque = false
        view.scrollView.isScrollEnabled = false
        view.allowsLinkPreview = false // 长按倍速时不要系统空胶囊预览/呼出框
        view.customUserAgent = Net.ua
        view.navigationDelegate = self
        return view
    }()

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func ensurePage(referer: String?) {
        // 以 Referer 主机为 baseURL 加载播放页，媒体请求带上对应来源
        let base = referer.flatMap { URL(string: $0) }
        pageReady = false
        webView.loadHTMLString(Self.playerHTML, baseURL: base)
        // 兜底：导航回调没来时延迟执行 pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, !self.pageReady else { return }
            self.pageReady = true
            let pending = self.pendingLoad
            self.pendingLoad = nil
            pending?()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !pageReady else { return }
        pageReady = true
        let pending = pendingLoad
        pendingLoad = nil
        pending?()
    }

    private func js(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    private static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(text.dropFirst().dropLast())
    }

    func load(urlString: String, resumeAt: Double = 0) {
        stopped = false
        errorText = nil
        failureFired = false
        endedFired = false
        isLoading = true
        lastURLString = urlString
        lastResumeAt = resumeAt
        triedWithoutReferer = false
        loadGeneration += 1
        usedFilteredPlaylist = false
        triedOriginalAfterFilter = false
        if urlString.hasPrefix("drpyplay://") {
            // Panda 内置源集地址：先经脚本 lazy 解析真实媒体地址
            Task {
                do {
                    let resolved = try await CMSService.resolveDrpyPlay(urlString)
                    await MainActor.run {
                        guard !self.stopped, self.lastURLString == urlString else { return }
                        self.lastHeaders = resolved.headers
                        self.loadResolved(urlString: resolved.url, resumeAt: resumeAt,
                                          referer: resolved.headers["Referer"]
                                              ?? resolved.headers["referer"])
                    }
                } catch {
                    await MainActor.run {
                        guard !self.stopped else { return }
                        self.isLoading = false
                        self.errorText = error.localizedDescription
                        if !self.failureFired {
                            self.failureFired = true
                            self.onFailure?(error.localizedDescription)
                        }
                    }
                }
            }
            return
        }
        loadResolved(urlString: urlString, resumeAt: resumeAt, referer: nil)
    }

    private func loadResolved(urlString: String, resumeAt: Double, referer: String?,
                              allowAdFilter: Bool = true) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed)
                ?? URL(string: trimmed.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? "") else {
            fail("播放地址无效：\(trimmed.prefix(60))")
            return
        }
        lastResolvedURLString = trimmed
        // m3u8 去广告：先过滤广告切片（约3秒预算），失败/无广告直连原地址
        let removeAds = UserDefaults.standard.object(forKey: "cattv.playback.removeAds") as? Bool ?? true
        if allowAdFilter, removeAds, trimmed.lowercased().contains(".m3u8") {
            let generation = loadGeneration
            let headers = lastHeaders
            let fetchReferer = referer ?? url.host.map { "https://\($0)/" }
            Task {
                let filtered = await HLSAdFilter.filteredPlaylistURL(
                    original: url, referer: fetchReferer, headers: headers)
                await MainActor.run {
                    guard !self.stopped, generation == self.loadGeneration else { return }
                    self.usedFilteredPlaylist = filtered != nil
                    self.startPlayback(playURL: filtered ?? url, originalString: trimmed,
                                       resumeAt: resumeAt, referer: referer)
                }
            }
            return
        }
        usedFilteredPlaylist = false
        startPlayback(playURL: url, originalString: trimmed, resumeAt: resumeAt, referer: referer)
    }

    private func startPlayback(playURL url: URL, originalString trimmed: String,
                               resumeAt: Double, referer: String?) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let effectiveReferer = triedWithoutReferer ? nil
            : (referer ?? URL(string: trimmed)?.host.map { "https://\($0)/" })
        let isMedia = CMSService.isDirectMedia(trimmed)
            || trimmed.lowercased().contains(".m3u8")
        ensurePage(referer: effectiveReferer)
        pendingLoad = { [weak self] in
            guard let self = self, !self.stopped else { return }
            if isMedia {
                self.js("window.__load(\(Self.jsString(url.absoluteString)), \(resumeAt), "
                        + "\(self.rate), \(Self.jsString(self.title)), "
                        + "\(self.showBack), \(self.showLines), \(self.danmakuOn));"
                        + "window.__setAccent && window.__setAccent(\(Self.jsString(Theme.playerAccentHex)))")
                // 弹幕在网页层渲染：新页面建好后把设置和已有弹幕数据推过去
                // （切集时 loadDanmaku 可能先于页面 ready 完成，这里兜底补推最新一份）
                self.pushDanmakuSettings()
                self.pushDanmakuItems()
            } else {
                // 非直链（分享页/腾讯芒果网页等）不能用：直接报失败，
                // 由上层自动换线路/逐个试源列表的源，不再停在广告页（v3.4）
                self.fail("当前地址不是可播放直链")
            }
        }
        isPlaying = true
        setupRemoteCommands()
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isLoading, !self.stopped else { return }
            if self.current <= 0 {
                self.fail("加载超时，线路无响应")
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        // 过滤后列表播不了：先回退原地址直连，再谈换源
        if usedFilteredPlaylist, !triedOriginalAfterFilter, !lastResolvedURLString.isEmpty {
            triedOriginalAfterFilter = true
            usedFilteredPlaylist = false
            isLoading = true
            loadResolved(urlString: lastResolvedURLString, resumeAt: lastResumeAt,
                         referer: nil, allowAdFilter: false)
            return
        }
        if !triedWithoutReferer, !lastURLString.isEmpty,
           CMSService.isDirectMedia(lastURLString) {
            triedWithoutReferer = true
            isLoading = true
            loadResolved(urlString: lastURLString, resumeAt: lastResumeAt, referer: nil,
                         allowAdFilter: false)
            return
        }
        isLoading = false
        errorText = message
        guard !failureFired else { return }
        failureFired = true
        onFailure?(message)
    }

    // MARK: JS 桥回传

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let current = body["current"] as? NSNumber, current.doubleValue.isFinite {
                self.current = current.doubleValue
                self.currentUpdatedAt = Date()
            }
            if let duration = body["duration"] as? NSNumber, duration.doubleValue > 0 {
                self.duration = duration.doubleValue
            }
            if let playing = body["playing"] as? Bool { self.isPlaying = playing }
            switch type {
            case "ready":
                self.isLoading = false
                self.errorText = nil
            case "loading":
                if self.current <= 0 { self.isLoading = true }
            case "ended":
                // 切集/换源时旧视频可能误报 ended，只认真播到结尾的，避免高亮跳到下一集
                let endCurrent = (body["current"] as? NSNumber)?.doubleValue ?? self.current
                let endDuration = (body["duration"] as? NSNumber)?.doubleValue ?? self.duration
                if endDuration > 0 && endCurrent < endDuration - 2 { break }
                if !self.endedFired {
                    self.endedFired = true
                    self.isPlaying = false
                    self.onEnded?()
                }
            case "error":
                if self.isLoading || self.current < 2 {
                    self.fail("播放失败，线路无响应或格式不支持")
                }
            case "back":
                self.onBackRequest?()
            case "lines":
                self.onLinesRequest?()
            case "fullscreen":
                self.onFullscreenRequest?()
            case "episodes":
                self.onEpisodesRequest?()
            case "danmaku":
                if let on = body["on"] as? Bool {
                    self.danmakuOn = on
                    self.onDanmakuToggle?(on)
                }
            case "danmakuSettings":
                self.onDanmakuSettingsRequest?()
            case "controls":
                if let visible = body["visible"] as? Bool { self.controlsVisible = visible }
            case "rate":
                if let rate = body["rate"] as? NSNumber { self.rate = rate.floatValue }
            default:
                break
            }
        }
    }

    /// 面板里切换弹幕开关：同步 JS 按钮文字（弹幕开/关），并回调上层（空弹幕时重拉）
    func setDanmakuOn(_ on: Bool) {
        danmakuOn = on
        syncDanmakuButton()
        onDanmakuToggle?(on)
    }

    /// 只同步 JS 按钮文字，不触发重拉回调（手动匹配片名时用，避免原片名请求覆盖）
    func syncDanmakuButton() {
        if pageReady { js("window.__setDanmaku && window.__setDanmaku(\(danmakuOn))") }
    }

    func setPictureFill(_ fill: Bool) {
        if pageReady { js("window.__setFill && window.__setFill(\(fill))") }
    }

    func syncChrome(title: String, showBack: Bool, showLines: Bool, showEpisodes: Bool = false) {
        let titleChanged = title != self.title
        let linesChanged = showLines != self.showLines
        self.title = title
        self.showBack = showBack
        self.showLines = showLines
        if pageReady {
            // 标题无条件同步：playCurrent 会先改 self.title，只看 titleChanged 会漏发给 JS，切集后标题停在上一集
            _ = titleChanged
            js("window.__setTitle(\(Self.jsString(title)))")
            if linesChanged { js("window.__setLinesVisible(\(showLines))") }
            js("window.__setEpisodesVisible && window.__setEpisodesVisible(\(showEpisodes))")
            js("window.__setAccent && window.__setAccent(\(Self.jsString(Theme.playerAccentHex)))")
        }
    }

    func loadSubtitle(urlString: String) {
        Task {
            let cues = await SubtitleService.load(urlString: urlString)
            await MainActor.run { self.subtitles = cues }
        }
    }

    var currentSubtitle: String? {
        guard subtitleOn else { return nil }
        return subtitles.first { current >= $0.start && current <= $0.end }?.text
    }

    func updateNowPlaying(title: String) {
        var info: [String: Any] = [MPMediaItemPropertyTitle: title,
                                   MPNowPlayingInfoPropertyElapsedPlaybackTime: current,
                                   MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.playCommand.addTarget { [weak self] _ in self?.js("window.__play()"); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.js("window.__pause()"); return .success }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.seek(by: 10); return .success }
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.seek(by: -10); return .success }
    }

    func toggle() {
        guard !stopped else { return }
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard !stopped else { return }
        js("window.__play()"); isPlaying = true
    }

    func pause() {
        guard !stopped else { return }
        js("window.__pause()"); isPlaying = false
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        js("window.__seek(\(target))")
        current = target
    }

    func seek(by delta: Double) { seek(to: current + delta) }

    func setRate(_ newRate: Float) {
        rate = newRate
        js("window.__setRate(\(newRate))")
    }

    func startPiP() { js("window.__pip()") }

    func stop() {
        // 退出播放页彻底停声
        stopped = true
        loadGeneration += 1
        watchdog?.cancel(); watchdog = nil
        pendingLoad = nil
        onProgress?(current, duration)
        onFailure = nil
        onEnded = nil
        js("window.__stop()")
        isPlaying = false
        isLoading = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 弹幕网页层同步（渲染在播放器 HTML 的 canvas 里，video 时间直接驱动）

    /// 把当前弹幕数据注入网页层（紧凑数组 [time, text, color, mode]，几千条也不大）
    func pushDanmakuItems() {
        guard pageReady else { return }
        let rows: [[Any]] = danmakuItems.map { [$0.time, $0.text, Int($0.color), $0.mode] }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let json = String(data: data, encoding: .utf8) else { return }
        js("window.__setDanmakuItems && window.__setDanmakuItems(\(json))")
    }

    /// 把弹幕设置同步给网页层；不传参时从 UserDefaults 读（面板 AppStorage 写入的同一批键）
    func pushDanmakuSettings(fontSize: Double? = nil, opacity: Double? = nil,
                             area: Double? = nil, speed: Double? = nil,
                             colorMode: String? = nil, blockWords: String? = nil) {
        guard pageReady else { return }
        let defaults = UserDefaults.standard
        let settings: [String: Any] = [
            "fontSize": fontSize ?? (defaults.object(forKey: "cattv.danmaku.fontSize") as? Double) ?? 15,
            "opacity": opacity ?? (defaults.object(forKey: "cattv.danmaku.opacity") as? Double) ?? 1,
            "area": area ?? (defaults.object(forKey: "cattv.danmaku.area") as? Double) ?? 0.5,
            "speed": speed ?? (defaults.object(forKey: "cattv.danmaku.speed") as? Double) ?? 8,
            "colorMode": colorMode ?? defaults.string(forKey: "cattv.danmaku.colorMode") ?? "original",
            "blockWords": (blockWords ?? defaults.string(forKey: "cattv.danmaku.blockWords") ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: settings),
              let json = String(data: data, encoding: .utf8) else { return }
        js("window.__setDanmakuSettings && window.__setDanmakuSettings(\(json))")
    }

    func loadDanmaku(sources: [MediaSource], title: String, episode: String) {
        danmakuItems = []
        pushDanmakuItems() // 切集先清掉网页层上一集弹幕
        danmakuStatus = "弹幕加载中…"
        danmakuGeneration += 1
        let generation = danmakuGeneration
        Task {
            // 五大平台弹幕优先，无结果再走用户添加的弹幕源
            // generation 校验：切集后上一集的慢请求回来不能覆盖当前集弹幕
            let platformItems = await PlatformDanmakuService.fetch(title: title, episode: episode)
            if !platformItems.isEmpty {
                await MainActor.run {
                    guard generation == self.danmakuGeneration else { return }
                    self.danmakuItems = platformItems
                    self.pushDanmakuItems()
                    self.danmakuStatus = "弹幕 \(platformItems.count) 条"
                }
                return
            }
            for source in sources {
                let items = await DanmakuService.fetch(base: source.url, title: title, episode: episode)
                if !items.isEmpty {
                    await MainActor.run {
                        guard generation == self.danmakuGeneration else { return }
                        self.danmakuItems = items
                        self.pushDanmakuItems()
                        self.danmakuStatus = "弹幕 \(items.count) 条"
                    }
                    return
                }
            }
            await MainActor.run {
                guard generation == self.danmakuGeneration else { return }
                self.danmakuStatus = "未找到弹幕"
            }
        }
    }
}

// MARK: - 视频层 + 投屏按钮

struct RoutePicker: UIViewRepresentable {
    var tint: UIColor = .white
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.activeTintColor = tint
        view.tintColor = tint
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.activeTintColor = tint
        uiView.tintColor = tint
    }
}

// MARK: - 弹幕层

struct DanmakuOverlay: View {
    @ObservedObject var controller: PlayerController
    @AppStorage("cattv.danmaku.fontSize") private var fontSize = 15.0
    @AppStorage("cattv.danmaku.opacity") private var opacity = 1.0
    @AppStorage("cattv.danmaku.area") private var area = 0.5
    @AppStorage("cattv.danmaku.speed") private var speed = 8.0
    @AppStorage("cattv.danmaku.colorMode") private var colorMode = "original"
    @AppStorage("cattv.danmaku.blockWords") private var blockWords = ""
    var body: some View {
        // TimelineView 本地插值时间：弹幕平滑滚动，不再每 0.5 秒跳一格
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !controller.danmakuOn || !controller.isPlaying)) { timeline in
            GeometryReader { geo in
                let now = controller.current + (controller.isPlaying
                    ? min(2.0, timeline.date.timeIntervalSince(controller.currentUpdatedAt) * Double(controller.rate)) : 0)
                // Canvas 直接绘制：每帧只画图，不创建 90 个 Text View 重排，
                // 长按倍速时弹幕移动更快也不再一抖一抖
                Canvas { context, size in
                    guard controller.danmakuOn else { return }
                    context.opacity = opacity
                    for item in visibleItems(now: now) {
                        let point = CGPoint(x: xOffset(item, width: size.width, now: now),
                                            y: laneY(item, height: size.height))
                        context.draw(
                            Text(item.text)
                                .font(.system(size: fontSize, weight: .medium))
                                .foregroundColor(color(item)),
                            at: point, anchor: .topLeading)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .allowsHitTesting(false)
        .clipped()
    }

    private func visibleItems(now: Double) -> [DanmakuItem] {
        // 弹幕按时间排序，只取最近窗口，避免每帧全量过滤几千条
        let items = controller.danmakuItems
        let blocked = blockWords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // 二分定位当前时刻：之前从数组尾部往回扫，每帧要跳过全部未来弹幕（几千条），倍速时更卡
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].time <= now { lo = mid + 1 } else { hi = mid }
        }
        var result: [DanmakuItem] = []
        var index = lo - 1
        while index >= 0 {
            let item = items[index]
            index -= 1
            if now - item.time >= speed { break }
            if blocked.contains(where: { item.text.contains($0) }) { continue }
            result.append(item)
            if result.count >= 90 { break }
        }
        return result
    }

    private func xOffset(_ item: DanmakuItem, width: CGFloat, now: Double) -> CGFloat {
        if item.mode == 4 || item.mode == 5 {
            return max(0, (width - 200) / 2)
        }
        let progress = (now - item.time) / speed
        return width - CGFloat(progress) * (width + 260)
    }

    private func laneY(_ item: DanmakuItem, height: CGFloat) -> CGFloat {
        let usable = max(120, height * CGFloat(area))
        let laneHeight = max(22, CGFloat(fontSize) + 11)
        let lanes = max(4, Int(usable / laneHeight))
        let lane = abs(item.text.hashValue) % lanes
        if item.mode == 4 { return height - CGFloat(lane + 1) * laneHeight }
        return 12 + CGFloat(lane) * laneHeight
    }

    private func color(_ item: DanmakuItem) -> Color {
        if colorMode == "white" { return .white }
        var value = item.color
        if colorMode == "colorful" && (value == 0xFFFFFF || value == 0) {
            let palette: [UInt32] = [0xFF6B9D, 0xFFD93D, 0x6BCBFF, 0x95E06C, 0xC39BFF, 0xFF9F68]
            value = palette[abs(item.text.hashValue) % palette.count]
        }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - 播放画面 + 控件 + 手势

/// 承载网页播放器 WKWebView 的容器
final class WebContainerView: UIView {
    weak var hosted: UIView?
    override func layoutSubviews() {
        super.layoutSubviews()
        hosted?.frame = bounds
    }
}

struct WebPlayerSurfaceView: UIViewRepresentable {
    var controller: PlayerController
    var onBack: (() -> Void)? = nil
    func makeUIView(context: Context) -> WebContainerView {
        let container = WebContainerView()
        container.backgroundColor = .black
        attach(to: container)
        return container
    }
    func updateUIView(_ container: WebContainerView, context: Context) {
        attach(to: container)
    }
    private func attach(to container: WebContainerView) {
        let webView = controller.webView
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if webView.superview !== container {
            webView.removeFromSuperview()
            container.addSubview(webView)
        }
        container.hosted = webView
        webView.frame = container.bounds
    }
    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: WebContainerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 180)
    }
}

/// 播放器内可选取的播放源（同一部影片在不同源的条目）
struct PlayerSourceOption: Identifiable {
    var source: MediaSource
    var item: VodItem
    var lineCount: Int
    var episodeCount: Int
    /// 自动刷新可播放源时探测同一集的延迟；nil = 未响应/待验证
    var speedMs: Int? = nil
    var probeLabel: String = ""
    var id: String { source.url + "|" + item.id }
    var subtitle: String {
        var text = "\(lineCount) 条线路 · 共 \(episodeCount) 集"
        if !probeLabel.isEmpty { text += " · \(probeLabel)" }
        return text
    }
}

struct PlayerSurface: View {
    @ObservedObject var controller: PlayerController
    var title: String
    var lineNames: [String] = []
    var resolutionLabels: [String: String] = [:]
    var speedLabels: [String: String] = [:]
    var selectedLine: Int = 0
    var onSelectLine: ((Int) -> Void)? = nil
    var onBack: (() -> Void)? = nil
    var onFullscreen: (() -> Void)? = nil
    var isFullscreen: Bool = false
    var sourceOptions: [PlayerSourceOption] = []
    var currentSourceURL: String = ""
    var autoSource: Bool = true
    var loadingSources: Bool = false
    var onSelectSource: ((PlayerSourceOption) -> Void)? = nil
    var onAutoSource: (() -> Void)? = nil
    /// 打开线路/换源抽屉时回调：上层借此加载全部影视源供手动选取
    var onShowSources: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var watchManager: WatchTogetherManager? = nil
    var watchFilmTitle: String = ""
    var watchEpisode: String = ""
    var watchPic: String = ""
    var watchYear: String = ""
    var watchTypeName: String = ""
    var watchRemarks: String = ""
    var watchScore: String = ""
    var watchArea: String = ""
    var watchActor: String = ""
    var onSyncEpisode: ((String) -> Void)? = nil
    var episodeNames: [String] = []
    var currentEpisodeIndex: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    /// 弹幕手动匹配：当前片名/集数，及上层重拉弹幕回调（带弹幕源）；为空时只走平台弹幕
    var danmakuTitle: String = ""
    var danmakuEpisode: String = ""
    var onRematchDanmaku: ((String) -> Void)? = nil
    @State private var showSourceDrawer = false
    @State private var showEpisodeDrawer = false
    @State private var showDanmakuDrawer = false
    @State private var showWatchTogether = false
    @AppStorage("cattv.danmaku.fontSize") private var danmakuFontSize = 15.0
    @AppStorage("cattv.danmaku.opacity") private var danmakuOpacity = 1.0
    @AppStorage("cattv.danmaku.area") private var danmakuArea = 0.5
    @AppStorage("cattv.danmaku.speed") private var danmakuSpeed = 8.0
    @AppStorage("cattv.danmaku.colorMode") private var danmakuColorMode = "original"
    @AppStorage("cattv.danmaku.blockWords") private var danmakuBlockWords = ""
    @State private var blockWordInput = ""
    @State private var matchTitleInput = ""

    var body: some View {
        ZStack {
            Color.black
            WebPlayerSurfaceView(controller: controller, onBack: onBack)
            // 弹幕已搬进播放器网页层 canvas（与 video 同层、video 时间直接驱动），
            // 原生 DanmakuOverlay 停用，避免双层弹幕
            if let watchManager = watchManager, watchManager.inRoom {
                WatchChatOverlay(manager: watchManager)
            }
            VStack {
                Spacer()
                if let sub = controller.currentSubtitle {
                    Text(sub).font(.system(size: 17, weight: .medium)).foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Color.black.opacity(0.55)).cornerRadius(8)
                        .padding(.bottom, 84).padding(.horizontal, 20)
                }
            }
            .allowsHitTesting(false)
            if controller.isLoading {
                VStack(spacing: 10) {
                    ProgressView().progressViewStyle(.circular).tint(.white)
                    Text("加载中…").font(.caption).foregroundColor(.white)
                }
                .padding(18).background(Color.black.opacity(0.55)).cornerRadius(12)
                .allowsHitTesting(false)
            }
            if let error = controller.errorText, !controller.isLoading {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(error).font(.caption).foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button("重试") { onRetry?() }
                            .font(.subheadline.bold()).foregroundColor(.black)
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .background(Theme.accent).cornerRadius(10)
                        Button("换线路/换源") { openSourceDrawer() }
                        .font(.subheadline.bold()).foregroundColor(.white)
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(Color.white.opacity(0.22)).cornerRadius(10)
                    }
                    .buttonStyle(.plain)
                }
                .padding(16).background(Color.black.opacity(0.72)).cornerRadius(12)
                .padding(.horizontal, 30)
            }
            // 右上角：一起看（投屏左边，液态玻璃）+ 原生投屏，与网页控件同步显隐
            VStack {
                HStack(spacing: 8) {
                    Spacer()
                    if watchManager != nil {
                        Button { showWatchTogether = true } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "person.2.fill")
                                Text("一起看")
                            }
                            .font(.system(size: 15))
                            .foregroundColor(.white.opacity(0.95))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .liquidGlass(cornerRadius: 20)
                        }
                        .buttonStyle(.plain)
                    }
                    ZStack(alignment: .trailing) {
                        RoutePicker(tint: .clear)
                            .frame(width: 92, height: 46)
                        HStack(spacing: 5) {
                            Image(systemName: "airplayvideo")
                            Text("投屏")
                        }
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.95))
                        .allowsHitTesting(false)
                    }
                }
                Spacer()
            }
            .padding(.top, 4).padding(.trailing, 14)
            .opacity(controller.controlsVisible ? 1 : 0)
            .allowsHitTesting(controller.controlsVisible)
            .animation(.easeInOut(duration: 0.25), value: controller.controlsVisible)
            if showSourceDrawer {
                sourceDrawer
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            if showEpisodeDrawer {
                episodeDrawer
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            if showDanmakuDrawer {
                danmakuDrawer
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showSourceDrawer)
        .animation(.easeInOut(duration: 0.22), value: showEpisodeDrawer)
        .animation(.easeInOut(duration: 0.22), value: showDanmakuDrawer)
        .onAppear { wireController() }
        .onChange(of: title) { _ in wireController() }
        .onChange(of: danmakuTitle) { newTitle in
            // 切片/切集后片名输入跟随当前片（手动改过的不覆盖）
            if matchTitleInput.isEmpty { matchTitleInput = newTitle }
        }
        .onChange(of: sourceOptions.count) { _ in wireController() }
        .onChange(of: danmakuFontSize) { v in controller.pushDanmakuSettings(fontSize: v) }
        .onChange(of: danmakuOpacity) { v in controller.pushDanmakuSettings(opacity: v) }
        .onChange(of: danmakuArea) { v in controller.pushDanmakuSettings(area: v) }
        .onChange(of: danmakuSpeed) { v in controller.pushDanmakuSettings(speed: v) }
        .onChange(of: danmakuColorMode) { v in controller.pushDanmakuSettings(colorMode: v) }
        .onChange(of: danmakuBlockWords) { v in controller.pushDanmakuSettings(blockWords: v) }
        .onChange(of: watchEpisode) { _ in wireController() }
        .sheet(isPresented: $showWatchTogether) {
            if let watchManager = watchManager {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Spacer()
                        Button { showWatchTogether = false } label: {
                            Image(systemName: "xmark").font(.subheadline)
                                .foregroundColor(Theme.text)
                                .frame(width: 36, height: 36).liquidGlass(cornerRadius: 18)
                        }
                        .buttonStyle(.plain)
                    }
                    WatchTogetherSection(manager: watchManager, controller: controller,
                                         title: watchFilmTitle, episode: watchEpisode) { name in
                        onSyncEpisode?(name)
                    }
                    Spacer(minLength: 0)
                }
                .padding(18)
                .background(.ultraThinMaterial)
            }
        }
    }

    /// 打开线路/换源抽屉，并通知上层加载影视源列表（打开就能看到、能选取）
    private func openSourceDrawer() {
        withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = true }
        onShowSources?()
    }

    /// 网页播放器控件（返回/线路/弹幕/倍速/全屏）在 HTML 里，回调接回原生抽屉与返回
    private func wireController() {
        // 一起看上下文持续同步（面板关着切集也要广播新集）
        watchManager?.updateContext(controller: controller, title: watchFilmTitle,
                                    episode: watchEpisode, pic: watchPic, year: watchYear,
                                    typeName: watchTypeName, remarks: watchRemarks,
                                    score: watchScore, area: watchArea, actor: watchActor,
                                    onSyncEpisode: onSyncEpisode)
        controller.onBackRequest = onBack
        // 全屏走原生 fullScreenCover（带一起看/投屏），不走系统视频全屏
        controller.onFullscreenRequest = onFullscreen
        if isFullscreen { controller.controlsVisible = true }
        controller.setPictureFill(false) // 全屏完整显示不裁剪，想满屏点「画面」选填充或拉伸
        controller.onLinesRequest = {
            withAnimation(.easeInOut(duration: 0.22)) { showDanmakuDrawer = false }
            if showSourceDrawer {
                withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
            } else {
                openSourceDrawer()
            }
        }
        controller.onEpisodesRequest = {
            withAnimation(.easeInOut(duration: 0.22)) {
                showDanmakuDrawer = false
                showEpisodeDrawer.toggle()
            }
        }
        controller.onDanmakuSettingsRequest = {
            if matchTitleInput.isEmpty {
                matchTitleInput = danmakuTitle.isEmpty ? title : danmakuTitle
            }
            withAnimation(.easeInOut(duration: 0.22)) {
                showSourceDrawer = false
                showEpisodeDrawer = false
                showDanmakuDrawer.toggle()
            }
        }
        controller.syncChrome(title: title, showBack: onBack != nil,
                              showLines: !lineNames.isEmpty || !sourceOptions.isEmpty,
                              showEpisodes: !episodeNames.isEmpty)
        // 全屏往返 surface 重建时，把弹幕设置补推给网页层（数据在页面里不丢）
        controller.pushDanmakuSettings(fontSize: danmakuFontSize, opacity: danmakuOpacity,
                                       area: danmakuArea, speed: danmakuSpeed,
                                       colorMode: danmakuColorMode, blockWords: danmakuBlockWords)
    }


    /// 弹幕设置抽屉（照 Panda 参考图）：右侧液态玻璃，开关/不透明度/字号/区域/速度/颜色/屏蔽词/片名匹配
    private var danmakuDrawer: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                Color.black.opacity(0.25)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.22)) { showDanmakuDrawer = false }
                    }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text("弹幕设置").font(.headline).foregroundColor(.white)
                        if !controller.danmakuStatus.isEmpty {
                            Text(controller.danmakuStatus)
                                .font(.caption).foregroundColor(.white.opacity(0.55)).lineLimit(1)
                        }
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) { showDanmakuDrawer = false }
                        } label: {
                            Image(systemName: "xmark").foregroundColor(.white)
                                .frame(width: 32, height: 32).liquidGlass(cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("弹幕开关").font(.subheadline).foregroundColor(.white)
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { controller.danmakuOn },
                                    set: { controller.setDanmakuOn($0) }))
                                    .labelsHidden()
                                    .tint(Theme.accent)
                            }
                            HStack(spacing: 10) {
                                Text("不透明度").font(.subheadline).foregroundColor(.white)
                                    .fixedSize(horizontal: true, vertical: false)
                                Slider(value: $danmakuOpacity, in: 0.2...1, step: 0.05)
                                    .tint(Theme.accent)
                                Text("\(Int(danmakuOpacity * 100))%")
                                    .font(.caption).foregroundColor(.white.opacity(0.7))
                                    .frame(width: 40, alignment: .trailing)
                            }
                            danmakuOptionRow(label: "字号",
                                             options: [16, 20, 22, 26, 30].map { (Double($0), "\($0)") },
                                             selected: { abs(danmakuFontSize - $0) < 0.5 },
                                             pick: { danmakuFontSize = $0 })
                            danmakuOptionRow(label: "显示区域",
                                             options: [(0.25, "1/4 屏"), (0.5, "半屏"),
                                                       (0.75, "3/4 屏"), (1.0, "全屏")],
                                             selected: { abs(danmakuArea - $0) < 0.03 },
                                             pick: { danmakuArea = $0 })
                            // speed 存的是滚动时长（秒，默认 8）：倍速 = 8 / 时长
                            danmakuOptionRow(label: "滚动速度",
                                             options: [0.75, 1.0, 1.25, 1.5].map {
                                                 (8.0 / $0, $0 == 1 ? "1x" : "\($0)x")
                                             },
                                             selected: { abs(danmakuSpeed - $0) < 0.05 },
                                             pick: { danmakuSpeed = $0 })
                            HStack(spacing: 8) {
                                Text("弹幕颜色").font(.subheadline).foregroundColor(.white)
                                    .fixedSize(horizontal: true, vertical: false)
                                ForEach([("colorful", "全彩"), ("original", "原色"), ("white", "纯白")],
                                        id: \.0) { mode, name in
                                    danmakuChip(name, selected: danmakuColorMode == mode) {
                                        danmakuColorMode = mode
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("屏蔽词").font(.subheadline).foregroundColor(.white)
                                HStack(spacing: 8) {
                                    danmakuTextField("多个词用逗号分隔", text: $blockWordInput)
                                    danmakuChip("添加", selected: false) { addBlockWords() }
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
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("片名匹配").font(.subheadline).foregroundColor(.white)
                                HStack(spacing: 8) {
                                    danmakuTextField("片名", text: $matchTitleInput)
                                    danmakuChip("匹配", selected: true) { rematchDanmaku() }
                                }
                                Text("匹配不到弹幕时改片名重试，按当前集匹配")
                                    .font(.caption2).foregroundColor(.white.opacity(0.5))
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 20)
                    }
                }
                .frame(width: min(340, geo.size.width * 0.85))
                .background(.ultraThinMaterial)
            }
        }
    }

    private var blockWordList: [String] {
        danmakuBlockWords.split(separator: ",")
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
        danmakuBlockWords = list.joined(separator: ",")
        blockWordInput = ""
    }

    private func removeBlockWord(_ word: String) {
        danmakuBlockWords = blockWordList.filter { $0 != word }.joined(separator: ",")
    }

    private func rematchDanmaku() {
        let name = matchTitleInput.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if let onRematchDanmaku = onRematchDanmaku {
            onRematchDanmaku(name)
        } else {
            // 直播/简单播放页没有弹幕源回调：只走五大平台弹幕
            controller.loadDanmaku(sources: [], title: name, episode: danmakuEpisode)
            controller.danmakuOn = true
            controller.syncDanmakuButton()
        }
    }

    private func danmakuOptionRow(label: String, options: [(Double, String)],
                                  selected: @escaping (Double) -> Bool,
                                  pick: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.subheadline).foregroundColor(.white)
                .fixedSize(horizontal: true, vertical: false)
            ForEach(options, id: \.0) { value, name in
                danmakuChip(name, selected: selected(value)) { pick(value) }
            }
            Spacer(minLength: 0)
        }
    }

    private func danmakuChip(_ name: String, selected: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name).font(.caption).lineLimit(1)
                .foregroundColor(selected ? .black : .white)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(selected ? Theme.accent : Color.white.opacity(0.14))
                .cornerRadius(14)
        }
        .buttonStyle(.plain)
    }

    private func danmakuTextField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .font(.subheadline).foregroundColor(.white)
            .autocapitalization(.none).disableAutocorrection(true)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color.white.opacity(0.12)).cornerRadius(9)
    }

    /// 全屏选集抽屉：右侧液态玻璃，点集切换
    private var episodeDrawer: some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.25)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.22)) { showEpisodeDrawer = false }
                }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("选集").font(.headline).foregroundColor(.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) { showEpisodeDrawer = false }
                    } label: {
                        Image(systemName: "xmark").foregroundColor(.white)
                            .frame(width: 36, height: 36).liquidGlass(cornerRadius: 18)
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 10)], spacing: 10) {
                        ForEach(Array(episodeNames.enumerated()), id: \.offset) { index, name in
                            Button {
                                onSelectEpisode?(index)
                                withAnimation(.easeInOut(duration: 0.22)) { showEpisodeDrawer = false }
                            } label: {
                                Text(name).font(.subheadline).lineLimit(1)
                                    .foregroundColor(index == currentEpisodeIndex ? .black : .white)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(index == currentEpisodeIndex ? Theme.accent : Color.white.opacity(0.14))
                                    .cornerRadius(10)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14).padding(.bottom, 18)
                }
            }
            .frame(width: 320)
            .background(.ultraThinMaterial)
        }
    }

    /// 右侧线路抽屉（照 Panda 参考图独立实现）：标题「线路」+ 关闭，
    /// 自动选择绿底行 + 各源/线路纯文字列表，点选切换源播同一集
    private var sourceDrawer: some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.25)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("线路 / 换源").font(.headline).foregroundColor(.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                    } label: {
                        Image(systemName: "xmark").font(.subheadline)
                            .foregroundColor(.white.opacity(0.85))
                            .frame(width: 40, height: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            onAutoSource?()
                            withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                        } label: {
                            HStack(spacing: 8) {
                                Text(autoSelectTitle).font(.subheadline).lineLimit(1)
                                Spacer()
                                if autoSource { Image(systemName: "checkmark") }
                            }
                            .foregroundColor(autoSource ? Theme.accent : .white.opacity(0.92))
                            .padding(.horizontal, 14).padding(.vertical, 13)
                            .background(autoSource ? Theme.accent.opacity(0.18) : Color.clear)
                            .cornerRadius(10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Text("影视源（自动刷新可播放源，点选切换播同一集）")
                            .font(.caption.bold()).foregroundColor(.white.opacity(0.55))
                            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
                        if loadingSources {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white)
                                Text("正在自动刷新可播放源…").font(.caption).foregroundColor(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8)
                        }
                        ForEach(sourceOptions) { option in
                            let isCurrent = option.source.url == currentSourceURL
                            Button {
                                onSelectSource?(option)
                                withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.source.name).font(.subheadline).lineLimit(1)
                                        Text(option.subtitle)
                                            .font(.caption2).foregroundColor(.white.opacity(0.55))
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Text("当前").font(.caption2.bold())
                                            .foregroundColor(Theme.accent)
                                        Image(systemName: "checkmark")
                                    }
                                }
                                .foregroundColor(isCurrent ? Theme.accent : .white.opacity(0.92))
                                .padding(.horizontal, 14).padding(.vertical, 11)
                                .background(isCurrent ? Theme.accent.opacity(0.18) : Color.clear)
                                .cornerRadius(10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if !loadingSources && sourceOptions.isEmpty {
                            Text("还没找到其他源，可点上方「自动选择」重试查找")
                                .font(.caption).foregroundColor(.white.opacity(0.6))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                        }
                        if !lineNames.isEmpty {
                            Text("当前源线路")
                                .font(.caption.bold()).foregroundColor(.white.opacity(0.55))
                                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
                            ForEach(Array(lineNames.enumerated()), id: \.offset) { index, name in
                                Button {
                                    onSelectLine?(index)
                                    withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(lineTitle(name)).font(.subheadline).lineLimit(1)
                                        Spacer()
                                        if index == selectedLine {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                    .foregroundColor(index == selectedLine ? Theme.accent : .white.opacity(0.92))
                                    .padding(.horizontal, 14).padding(.vertical, 13)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 20)
                }
            }
            .frame(width: 340)
            .background(Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.97))
        }
    }

    private var autoSelectTitle: String {
        if let current = sourceOptions.first(where: { $0.source.url == currentSourceURL }) {
            let line = lineNames.indices.contains(selectedLine) ? lineNames[selectedLine] : ""
            return line.isEmpty ? "自动选择 · \(current.source.name)"
                                : "自动选择 · \(current.source.name) / \(line)"
        }
        return "自动选择"
    }
    private func lineTitle(_ name: String) -> String {
        // 分辨率与延迟分开显示（v3.4）：线路 · 2K · 0ms
        var parts = [name]
        if let r = resolutionLabels[name], !r.isEmpty { parts.append(r) }
        if let m = speedLabels[name], !m.isEmpty { parts.append(m) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 手势层（UIKit 识别器：单击/双击左右/长按倍速/滑动）

struct GestureOverlay: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGPoint) -> Void
    var onLongPress: (Bool) -> Void
    var onPan: (CGSize, CGPoint, Bool) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.single(_:)))
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.double(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:)))
        longPress.minimumPressDuration = 0.45
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        view.addGestureRecognizer(single)
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: GestureOverlay
        private var panStart = CGPoint.zero
        init(parent: GestureOverlay) { self.parent = parent }

        @objc func single(_ gesture: UITapGestureRecognizer) { parent.onSingleTap() }
        @objc func double(_ gesture: UITapGestureRecognizer) {
            parent.onDoubleTap(gesture.location(in: gesture.view))
        }
        @objc func longPress(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { parent.onLongPress(true) }
            if gesture.state == .ended || gesture.state == .cancelled { parent.onLongPress(false) }
        }
        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            if gesture.state == .began { panStart = gesture.location(in: view) }
            let t = gesture.translation(in: view)
            let ended = gesture.state == .ended || gesture.state == .cancelled
            if abs(t.x) > 12 || abs(t.y) > 12 || ended {
                parent.onPan(CGSize(width: t.x, height: t.y), panStart, ended)
            }
        }
    }
}

// MARK: - 播放页（左播放器 + 右详情栏，截图3样式独立实现）


/// 演职员头像：按名拉豆瓣/维基头像（缓存），拉不到显示首字圆圈
struct CastAvatarView: View {
    var name: String
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Circle().fill(Theme.cardLight).frame(width: 56, height: 56)
            if let image = image {
                Image(uiImage: image).resizable().interpolation(.high)
                    .scaledToFill().frame(width: 56, height: 56)
                    .clipShape(Circle())
            } else {
                Text(String(name.prefix(1))).foregroundColor(Theme.text).font(.headline)
            }
        }
        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1).frame(width: 56, height: 56))
        .task(id: name) {
            guard let url = await ActorAvatarService.avatarURL(name: name) else { return }
            image = await PosterCache.load(url, maxPixel: 200)
        }
    }
}

struct PlayPageView: View {
    var item: VodItem
    var source: MediaSource?
    var initialEpisodeURL: String? = nil
    var initialEpisodeName: String = ""

    @EnvironmentObject var appearance: AppearanceStore
    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @Environment(\.presentationMode) var presentationMode

    @StateObject private var controller = PlayerController()
    @ObservedObject private var watchManager = WatchTogetherManager.shared // 全局共享：底部入口进的房间进播放页继续同步
    @State private var detail: VodItem?
    @State private var groupIndex = 0
    @State private var episodeIndex = 0
    @State private var playingEpisodeName = ""
    /// 实际在播的线路/集序号：标题、网格高亮、选集抽屉都以它为准，避免与 episodeIndex 脱节
    @State private var playingGroupIndex = 0
    @State private var playingEpisodeIndex = 0
    @State private var resolutionLabels: [String: String] = [:]
    @State private var related: [VodItem] = []
    @State private var expandedIntro = false
    @State private var episodePage = 0
    @State private var fullscreen = false
    @State private var started = false
    @State private var triedGroups: Set<Int> = []
    @State private var speedLabels: [String: String] = [:]
    @State private var toolMessage: String?
    @State private var sourceOptions: [PlayerSourceOption] = []
    @State private var activeSource: MediaSource?
    @State private var autoSource = true
    @State private var loadingSourceOptions = false
    /// 影视源列表是否已完整加载过（打开换源入口时加载一次，之后直接选取）
    @State private var sourceOptionsLoaded = false
    @State private var showSourcePicker = false
    @State private var triedSourceURLs: Set<String> = []
    // v3.4 失败自动逐个试源：候选队列只在失败时建，成功就不继续加载
    @State private var autoCandidateQueue: [MediaSource] = []
    @State private var autoQueueBuilt = false
    @State private var autoSwitching = false

    private var shown: VodItem { detail ?? item }
    private var favoriteID: String { (source?.url ?? shown.sourceURL) + "|" + shown.id }
    private var effectiveSource: MediaSource? { activeSource ?? source }
    private var groups: [PlayGroup] { CMSService.playGroups(from: shown) }
    private var currentGroup: PlayGroup? {
        groups.indices.contains(groupIndex) ? groups[groupIndex] : groups.first
    }
    private var currentEpisode: Episode? {
        guard let group = currentGroup else { return nil }
        return group.episodes.indices.contains(episodeIndex) ? group.episodes[episodeIndex] : group.episodes.first
    }
    /// 实际在播集名（还没起播时退回选中集）：标题/一起看/弹幕匹配统一用它
    private var playingName: String {
        playingEpisodeName.isEmpty ? (currentEpisode?.name ?? "") : playingEpisodeName
    }
    /// 网格/抽屉高亮判定：与标题同一数据源（实际在播集）
    private func isPlayingEpisode(group: PlayGroup, index: Int, episode: Episode) -> Bool {
        if playingEpisodeName.isEmpty { return index == episodeIndex }
        if groupIndex == playingGroupIndex { return index == playingEpisodeIndex }
        return Self.sameEpisode(episode.name, playingEpisodeName)
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                GeometryReader { geo in
                    let detailWidth = min(400, max(320, geo.size.width * 0.36)) // 详情页不收窄；播放器靠减小边距变大
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 10) {
                            playerArea
                                .frame(width: geo.size.width - detailWidth - 30)
                            if let toolMessage = toolMessage {
                                Text(toolMessage).font(.caption).foregroundColor(.white)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Color.black.opacity(0.55)).cornerRadius(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(width: geo.size.width - detailWidth - 30)
                        detailPanel
                            .frame(width: detailWidth)
                            .clipped()
                    }
                    .padding(10)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                }
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        playerArea
                        if let toolMessage = toolMessage {
                            Text(toolMessage).font(.caption).foregroundColor(.white)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Color.black.opacity(0.55)).cornerRadius(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        detailPanel
                    }
                    .padding(8)
                }
            }
        }
        .background(GlassBackground())
        .navigationBarHidden(true)
        .fullScreenCover(isPresented: $fullscreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                surface(isFullscreen: true)
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSourcePicker) { sourcePickerSheet }
        .onChange(of: toolMessage) { message in
            // 提示条几秒后自动消失，不长期挂在播放器下面；进行中的提示不消失
            guard let message = message, !message.contains("正在") else { return }
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if toolMessage == message { toolMessage = nil }
            }
        }
        .task { await setup() }
        .onAppear {
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: true)
        }
        .onDisappear {
            guard !fullscreen else { return }
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: false)
            saveProgress()
            controller.onProgress = nil
            controller.stop()
        }
    }

    private var playerArea: some View {
        Group {
            if fullscreen {
                // 全屏时内嵌处只留黑占位，同一 ksView 不被两处同时挂载
                Color.black
            } else {
                surface(isFullscreen: false)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .cornerRadius(14)
        .clipped()
    }

    private func surface(isFullscreen: Bool) -> some View {
        PlayerSurface(
            controller: controller,
            title: "\(shown.name) \(playingName)",
            lineNames: groups.map { $0.name },
            resolutionLabels: resolutionLabels,
            speedLabels: speedLabels,
            selectedLine: groupIndex,
            onSelectLine: { index in selectGroup(index) },
            onBack: {
                if isFullscreen { fullscreen = false }
                else { controller.stop(); presentationMode.wrappedValue.dismiss() }
            },
            onFullscreen: { fullscreen.toggle() },
            isFullscreen: isFullscreen,
            sourceOptions: sourceOptions,
            currentSourceURL: effectiveSource?.url ?? shown.sourceURL,
            autoSource: autoSource,
            loadingSources: loadingSourceOptions,
            onSelectSource: { option in switchSource(option) },
            onAutoSource: { Task { await autoSelectSource() } },
            onShowSources: { Task { await loadSourceOptionsIfNeeded() } },
            onRetry: {
                triedGroups = []
                triedSourceURLs = []
                autoCandidateQueue = []
                autoQueueBuilt = false
                toolMessage = "正在重试…"
                playCurrent(resume: false)
            },
            watchManager: watchManager,
            watchFilmTitle: shown.name,
            watchEpisode: playingName,
            watchPic: shown.pic, watchYear: shown.year, watchTypeName: shown.typeName,
            watchRemarks: shown.remarks, watchScore: shown.score, watchArea: shown.area,
            watchActor: shown.actor,
            onSyncEpisode: { episodeName in syncEpisode(named: episodeName) },
            episodeNames: currentGroup?.episodes.map { $0.name } ?? [],
            currentEpisodeIndex: playingEpisodeName.isEmpty ? episodeIndex
                : (groupIndex == playingGroupIndex ? playingEpisodeIndex
                   : (currentGroup?.episodes.firstIndex(where: {
                        Self.sameEpisode($0.name, playingEpisodeName)
                      }) ?? episodeIndex)),
            onSelectEpisode: { index in selectEpisode(index) },
            danmakuTitle: shown.name,
            danmakuEpisode: playingName,
            onRematchDanmaku: { name in
                controller.loadDanmaku(sources: store.danmakuSources,
                                       title: name, episode: playingName)
                controller.danmakuOn = true
                controller.syncDanmakuButton()
            })
    }

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Text(shown.name).font(.title3.bold()).foregroundColor(Theme.text)
                    Spacer()
                    Button {
                        favorites.toggle(FavoriteItem(
                            id: favoriteID, vodID: shown.id, name: shown.name, pic: shown.pic,
                            remarks: shown.remarks, year: shown.year, typeName: shown.typeName,
                            sourceName: source?.name ?? shown.sourceName,
                            sourceURL: source?.url ?? shown.sourceURL, addedAt: Date()))
                    } label: {
                        Label(favorites.contains(id: favoriteID) ? "已收藏" : "收藏",
                              systemImage: favorites.contains(id: favoriteID)
                                  ? "bookmark.fill" : "bookmark")
                            .font(.caption)
                            .foregroundColor(favorites.contains(id: favoriteID) ? Theme.accent : Theme.text)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.thinMaterial).cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    if !shown.score.isEmpty && shown.score != "0" && shown.score != "0.0" {
                        Text(shown.score).foregroundColor(Theme.score).fontWeight(.bold)
                    }
                    Text([shown.year, shown.area, shown.typeName, shown.lang, shown.duration, shown.remarks]
                        .filter { !$0.isEmpty }.joined(separator: "  "))
                        .foregroundColor(Theme.secondary)
                }
                .font(.caption)
                if !shown.content.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(shown.content)
                            .font(.caption).foregroundColor(Theme.secondary)
                            .lineLimit(expandedIntro ? nil : 3)
                        Button(expandedIntro ? "收起" : "展开") { expandedIntro.toggle() }
                            .font(.caption).foregroundColor(Theme.accent)
                    }
                }
                if let group = currentGroup {
                    episodeSection(group: group)
                } else {
                    Text("这个源没有返回可播放地址").foregroundColor(Theme.secondary).font(.subheadline)
                }
                if !shown.actor.isEmpty || !shown.director.isEmpty {
                    castSection
                }
                if !related.isEmpty {
                    relatedSection
                }
                // 详情栏不再显示「未找到弹幕」等弹幕状态小字，弹幕开关在播放器底栏
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.ultraThinMaterial)
        .cornerRadius(14)
        .clipped()
    }


    /// 选取影视源（详情栏点当前源打开）：自动选择 + 全部可播源，点选切换播同一集；
    /// 不能播放时仍会自动逐个试源换源，这里只是把手动选取入口找回来
    private var sourcePickerSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("选取影视源").font(.headline).foregroundColor(Theme.text)
                    Text(shown.name).font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                }
                Spacer()
                Button { showSourcePicker = false } label: {
                    Image(systemName: "xmark").foregroundColor(Theme.text)
                        .frame(width: 36, height: 36).liquidGlass(cornerRadius: 18)
                }
                .buttonStyle(.plain)
            }
            .padding(18)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        showSourcePicker = false
                        Task { await autoSelectSource() }
                    } label: {
                        HStack(spacing: 8) {
                            Text("自动选择（测速选最快，不能播自动换源）")
                                .font(.subheadline).lineLimit(1)
                            Spacer()
                            if autoSource { Image(systemName: "checkmark") }
                        }
                        .foregroundColor(autoSource ? Theme.accent : Theme.text)
                        .padding(.horizontal, 14).padding(.vertical, 13)
                        .background(autoSource ? Theme.accent.opacity(0.18) : Color.clear)
                        .cornerRadius(10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if loadingSourceOptions {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在自动刷新可播放源…").font(.caption).foregroundColor(Theme.secondary)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    ForEach(sourceOptions) { option in
                        let isCurrent = option.source.url == (effectiveSource?.url ?? shown.sourceURL)
                        Button {
                            switchSource(option)
                            showSourcePicker = false
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.source.name).font(.subheadline).lineLimit(1)
                                    Text(option.subtitle)
                                        .font(.caption2).foregroundColor(Theme.secondary)
                                }
                                Spacer()
                                if isCurrent {
                                    Text("当前").font(.caption2.bold()).foregroundColor(Theme.accent)
                                    Image(systemName: "checkmark")
                                }
                            }
                            .foregroundColor(isCurrent ? Theme.accent : Theme.text)
                            .padding(.horizontal, 14).padding(.vertical, 11)
                            .background(isCurrent ? Theme.accent.opacity(0.18) : Color.clear)
                            .cornerRadius(10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if !loadingSourceOptions && sourceOptions.isEmpty {
                        Text("还没找到其他源，可点上方「自动选择」重试查找")
                            .font(.caption).foregroundColor(Theme.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(GlassBackground())
    }

    private func timeLabel(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d", t / 60, t % 60)
    }

    private func episodeSection(group: PlayGroup) -> some View {
        let pageSize = 20
        let pageCount = max(1, (group.episodes.count + pageSize - 1) / pageSize)
        let page = min(episodePage, pageCount - 1)
        let start = page * pageSize
        let slice = Array(group.episodes[start..<min(start + pageSize, group.episodes.count)])
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("选集").font(.headline).foregroundColor(Theme.text)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Text("共\(group.episodes.count)集").font(.caption).foregroundColor(Theme.secondary)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                // 分辨率和延迟分开两个标签显示（v3.4）
                if let resolution = resolutionLabels[group.name] {
                    Text(resolution).font(.caption2.bold()).foregroundColor(Theme.accent)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .liquidGlass(cornerRadius: 8)
                }
                if let latency = speedLabels[group.name] {
                    Text(latency).font(.caption2.bold()).foregroundColor(Theme.accent)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .liquidGlass(cornerRadius: 8)
                }
                Spacer(minLength: 4)
                if pageCount > 1 {
                    Button {
                        episodePage = max(0, page - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption.bold()).foregroundColor(Theme.text)
                            .frame(width: 30, height: 26)
                            .liquidGlass(cornerRadius: 8)
                    }
                    .buttonStyle(.plain).disabled(page == 0)
                    .opacity(page == 0 ? 0.35 : 1)
                    Text("\(start + 1)-\(min(start + pageSize, group.episodes.count))")
                        .font(.caption).foregroundColor(Theme.secondary)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Button {
                        episodePage = min(pageCount - 1, page + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.bold()).foregroundColor(Theme.text)
                            .frame(width: 30, height: 26)
                            .liquidGlass(cornerRadius: 8)
                    }
                    .buttonStyle(.plain).disabled(page >= pageCount - 1)
                    .opacity(page >= pageCount - 1 ? 0.35 : 1)
                }
            }
            .frame(maxWidth: .infinity)
            // 当前源单独一行显示，避免被分辨率/延迟/分页挤压竖排；点它打开源列表手动选取/换源
            let currentSourceName = effectiveSource?.name ?? shown.sourceName
            if !currentSourceName.isEmpty {
                Button {
                    showSourcePicker = true
                    Task { await loadSourceOptionsIfNeeded() }
                } label: {
                    HStack(spacing: 3) {
                        Text(currentSourceName).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        Text("换源").foregroundColor(Theme.accent)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                            .foregroundColor(Theme.accent)
                    }
                    .font(.caption2.bold()).foregroundColor(Theme.text)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .liquidGlass(cornerRadius: 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if groups.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { index, g in
                            Button {
                                selectGroup(index)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(g.name).font(.caption)
                                    if let resolution = resolutionLabels[g.name] {
                                        Text(resolution).font(.caption2.bold())
                                    }
                                    if let latency = speedLabels[g.name] {
                                        Text(latency).font(.caption2.bold())
                                    }
                                }
                                .foregroundColor(Theme.text)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(index == groupIndex ? Theme.accent.opacity(0.45) : Color.clear)
                                .liquidGlass(cornerRadius: 9)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 52), spacing: 8), count: 4), spacing: 8) {
                ForEach(Array(slice.enumerated()), id: \.element.id) { offset, ep in
                    let index = start + offset
                    Button {
                        selectEpisode(index)
                    } label: {
                        Text(episodeShortName(ep.name, index: index))
                            .font(isPlayingEpisode(group: group, index: index, episode: ep)
                                  ? .subheadline.bold() : .subheadline)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .foregroundColor(Theme.text)
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .background(isPlayingEpisode(group: group, index: index, episode: ep)
                                        ? Theme.accent.opacity(0.45) : Color.clear)
                            .liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func episodeShortName(_ name: String, index: Int) -> String {
        let digits = name.filter { $0.isNumber }
        if name.count <= 4 { return name }
        if !digits.isEmpty && name.contains("集") { return digits }
        return name
    }

    private var castSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("演职员").font(.headline).foregroundColor(Theme.text)
            let names = (shown.director + "," + shown.actor)
                .components(separatedBy: CharacterSet(charactersIn: ",，/、"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 12) {
                ForEach(Array(names.prefix(8).enumerated()), id: \.offset) { _, name in
                    VStack(spacing: 5) {
                        CastAvatarView(name: name)
                        Text(name).font(.caption).foregroundColor(Theme.text).lineLimit(1)
                    }
                }
            }
        }
    }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("相关推荐").font(.headline).foregroundColor(Theme.text)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(related.prefix(10)) { rel in
                        NavigationLink(destination: PlayPageView(item: rel, source: source)) {
                            VodCell(item: rel).frame(width: Theme.posterCellWidth, alignment: .leading).clipped()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }


    /// 集数编号：第03集/第3集/03 都归一成 3，避免 03 与 3 对不上选错集
    private static func episodeNumber(_ name: String) -> Int? {
        if let start = name.firstIndex(of: "第"),
           let end = name[start...].firstIndex(of: "集") {
            let digits = name[name.index(after: start)..<end].filter { $0.isNumber }
            if let n = Int(digits) { return n }
        }
        let digits = name.filter { $0.isNumber }
        return Int(digits)
    }
    private static func sameEpisode(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let na = episodeNumber(a), let nb = episodeNumber(b) else { return false }
        return na == nb
    }

    /// 在某条线路里定位同一集：集名/集数优先，找不到才退回同序号（夹紧）
    private func locateEpisode(in group: PlayGroup, name: String, fallbackIndex: Int) -> Int {
        if !name.isEmpty,
           let index = group.episodes.firstIndex(where: { Self.sameEpisode($0.name, name) }) {
            return index
        }
        return min(max(0, fallbackIndex), max(0, group.episodes.count - 1))
    }

    private func setup() async {
        if groups.isEmpty, let source = effectiveSource {
            detail = try? await CMSService.fetchDetail(base: source.url, id: item.id)
        }
        // 已起播后 .task 重跑（全屏往返/视图重建）不能再定位初始集，
        // 否则 episodeIndex 被重置回初始集、标题与实际在播集脱节（标题第01集/高亮第04集）
        guard !started else { return }
        // 定位初始集（继续观看进来时）
        var located = false
        if let initial = initialEpisodeURL {
            outer: for (gi, group) in groups.enumerated() {
                for (ei, ep) in group.episodes.enumerated() where ep.url == initial {
                    groupIndex = gi; episodeIndex = ei; episodePage = ei / 20
                    located = true
                    break outer
                }
            }
        }
        // 换源后地址不同：按集名/集数定位同一集
        if !located, !initialEpisodeName.isEmpty {
            outer2: for (gi, group) in groups.enumerated() {
                for (ei, ep) in group.episodes.enumerated()
                where Self.sameEpisode(ep.name, initialEpisodeName) {
                    groupIndex = gi; episodeIndex = ei; episodePage = ei / 20
                    break outer2
                }
            }
        }
        if !started {
            started = true
            // 多线路时并行测速（最多等约1.2秒），自动选最快线路起播
            if groups.count > 1, initialEpisodeURL == nil {
                let candidates = groups
                let fastest: Int? = await withTaskGroup(of: (Int, Int)?.self) { group in
                    for (index, g) in candidates.enumerated() {
                        if let first = g.episodes.first {
                            group.addTask {
                                guard let ms = await Net.speedMs(urlString: first.url) else { return nil }
                                return (index, ms)
                            }
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        return (-1, Int.max)
                    }
                    var best: (Int, Int)?
                    for await result in group {
                        if let result = result {
                            if result.0 == -1 { break }
                            if best == nil || result.1 < best!.1 { best = result }
                            if result.1 < 400 { break } // 已经很快，不再等
                        }
                    }
                    group.cancelAll()
                    return best?.0
                }
                if let fastest = fastest, fastest != groupIndex {
                    let name = currentEpisode?.name ?? ""
                    groupIndex = fastest
                    episodeIndex = locateEpisode(in: groups[fastest], name: name,
                                                 fallbackIndex: episodeIndex)
                    episodePage = episodeIndex / 20
                }
            }
            playCurrent(resume: true)
        }
        probeAllLines()
        loadRelated()
        // v3.4：成功就不加载源列表；只有播放失败（或手动点自动选择）才加载源
        if groups.isEmpty {
            await autoSwitchToPlayableSource(message: "当前源没有可播放地址")
        }
    }

    /// 在单个源里找同一部影片（失败逐个试源时一次只加载一个源，成功就不加载后面的）
    private static func fetchOption(from src: MediaSource, title: String) async -> PlayerSourceOption? {
        guard let page = try? await CMSService.fetch(base: src.url, page: 1,
                                                     categoryID: nil, keyword: title),
              var hit = page.items.first(where: { $0.name == title })
                  ?? page.items.first(where: { $0.name.contains(title) }) else { return nil }
        if hit.playURL.isEmpty,
           let full = try? await CMSService.fetchDetail(base: src.url, id: hit.id) {
            hit = full
        }
        let groups = CMSService.playGroups(from: hit)
        guard !groups.isEmpty else { return nil }
        hit.sourceName = src.name
        hit.sourceURL = src.url
        let episodes = groups.map { $0.episodes.count }.max() ?? 0
        return PlayerSourceOption(source: src, item: hit,
                                  lineCount: groups.count, episodeCount: episodes)
    }

    /// 源列表顺序：已选取的源在前，其余源列表的源在后，同一地址只出现一次
    private func orderedCandidateSources() -> [MediaSource] {
        var seenURLs = Set<String>()
        return (store.selectedCMSSources + store.cmsSources)
            .filter { seenURLs.insert($0.url).inserted }
    }

    /// 打开换源入口（线路抽屉/详情栏源标签）时自动刷新可播放源：
    /// 重新查找全部源并探测同一集能不能播、延迟多少，打开就能看到并手动选取；
    /// 刷新期间保留旧列表显示，播放成功时仍不预加载，不打扰起播
    private func loadSourceOptionsIfNeeded() async {
        guard !loadingSourceOptions else { return }
        await loadSourceOptions()
    }

    /// 加载源列表找同一部影片（手动选取/自动选择时）
    private func loadSourceOptions() async {
        guard !loadingSourceOptions else { return }
        loadingSourceOptions = true
        let title = shown.name
        var sources = orderedCandidateSources()
        if let current = effectiveSource, !sources.contains(where: { $0.url == current.url }) {
            sources.append(current)
        }
        let options: [PlayerSourceOption] = await withTaskGroup(of: PlayerSourceOption?.self) { group in
            for src in sources {
                group.addTask { await Self.fetchOption(from: src, title: title) }
            }
            var collected: [PlayerSourceOption] = []
            for await option in group {
                if let option = option { collected.append(option) }
            }
            return collected
        }
        let currentURL = effectiveSource?.url ?? ""
        var bestByURL: [String: PlayerSourceOption] = [:]
        for option in options {
            if let old = bestByURL[option.source.url],
               old.episodeCount >= option.episodeCount { continue }
            bestByURL[option.source.url] = option
        }
        // 当前源搜不到同名时也把当前源放进列表，保证列表里能看到正在播的源
        if let current = effectiveSource, bestByURL[current.url] == nil, !groups.isEmpty {
            bestByURL[current.url] = PlayerSourceOption(
                source: current, item: shown, lineCount: groups.count,
                episodeCount: groups.map { $0.episodes.count }.max() ?? 0)
        }
        // 自动刷新可播放源：并行探测各源同一集直链能不能通、延迟多少，
        // 列表里直接标出可播延迟，未响应的排后面（仍可手动点选试播）
        let found = Array(bestByURL.values)
        let probed: [PlayerSourceOption] = await withTaskGroup(of: PlayerSourceOption.self) { group in
            for option in found {
                group.addTask {
                    var copy = option
                    if let target = self.episodeURL(for: option),
                       CMSService.isDirectMedia(target) {
                        copy.speedMs = await Net.speedMs(urlString: target, timeout: 4)
                        copy.probeLabel = copy.speedMs.map { "\($0)ms 可播" } ?? "未响应"
                    } else {
                        copy.probeLabel = "待验证"
                    }
                    return copy
                }
            }
            var collected: [PlayerSourceOption] = []
            for await option in group { collected.append(option) }
            return collected
        }
        sourceOptions = probed.sorted {
            if ($0.source.url == currentURL) != ($1.source.url == currentURL) {
                return $0.source.url == currentURL
            }
            switch ($0.speedMs, $1.speedMs) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.episodeCount > $1.episodeCount
            }
        }
        sourceOptionsLoaded = true
        loadingSourceOptions = false
    }

    /// 切换播放源，定位同一集并从当前进度续播
    private func switchSource(_ option: PlayerSourceOption) {
        if option.source.url == (effectiveSource?.url ?? shown.sourceURL) {
            autoSource = false
            return
        }
        saveProgress()
        let position = controller.current
        let episodeName = playingName
        let oldIndex = playingEpisodeName.isEmpty ? episodeIndex : playingEpisodeIndex
        detail = option.item
        activeSource = option.source
        autoSource = false
        triedGroups = []
        resolutionLabels = [:]
        speedLabels = [:]
        // 在新源里定位同一集：集名/集数优先，其次同序号
        var locatedGroup = 0
        var locatedEpisode = min(oldIndex, max(0, (groups.first?.episodes.count ?? 1) - 1))
        outer: for (gi, group) in groups.enumerated() {
            for (ei, ep) in group.episodes.enumerated()
            where Self.sameEpisode(ep.name, episodeName) {
                locatedGroup = gi; locatedEpisode = ei
                break outer
            }
        }
        groupIndex = locatedGroup
        episodeIndex = locatedEpisode
        episodePage = locatedEpisode / 20
        toolMessage = "已切换到源：\(option.source.name)"
        playCurrent(resume: true, resumeAtOverride: position > 5 ? position : nil)
        probeAllLines()
    }

    /// 同一集在某源的播放地址（集名/集数定位，找不到用第一集）
    private func episodeURL(for option: PlayerSourceOption) -> String? {
        let episodeName = playingName
        let groups = CMSService.playGroups(from: option.item)
        for g in groups {
            if let ep = g.episodes.first(where: {
                Self.sameEpisode($0.name, episodeName)
            }) { return ep.url }
        }
        return groups.first?.episodes.first?.url
    }

    /// 并行检测各源同一集能不能播（测速有响应=可播），返回最快的可播源
    private func fastestPlayableOption(excluding tried: Set<String>) async -> PlayerSourceOption? {
        let candidates = sourceOptions.filter { !tried.contains($0.source.url) }
        guard !candidates.isEmpty else { return nil }
        return await withTaskGroup(of: (PlayerSourceOption, Int)?.self) { group in
            for option in candidates {
                group.addTask {
                    guard let target = self.episodeURL(for: option),
                          let ms = await Net.speedMs(urlString: target) else { return nil }
                    return (option, ms)
                }
            }
            var best: (PlayerSourceOption, Int)?
            for await result in group {
                if let result = result, best == nil || result.1 < best!.1 {
                    best = result
                }
            }
            return best?.0
        }
    }

    /// 自动选择：测速各可播源同一集，选最快的切换
    private func autoSelectSource() async {
        autoSource = true
        if !sourceOptionsLoaded { await loadSourceOptions() }
        guard sourceOptions.count > 1 else {
            toolMessage = "只有一个可播源"
            return
        }
        toolMessage = "正在检测可播放的源…"
        if let fastest = await fastestPlayableOption(excluding: []) {
            if fastest.source.url == (effectiveSource?.url ?? shown.sourceURL) {
                toolMessage = "自动选择：当前源最快"
            } else {
                switchSource(fastest)
                autoSource = true
                toolMessage = "自动选择：\(fastest.source.name)"
            }
        } else {
            toolMessage = "自动选择测速无响应，保持当前源"
        }
    }

    /// 当前源不能播放/加载不出来/地址不能用：自动逐个加载源列表的源，
    /// 一个一个试（查同一部片 -> 探测同一集直链能不能通），
    /// 试到能播的就切换并自动播放、停止加载后面的源（成功就不加载）；
    /// 切换后播放再失败，会接着队列继续试下一个，直到源列表全部试完（v3.4）
    private func autoSwitchToPlayableSource(message: String) async {
        guard !autoSwitching else { return }
        autoSwitching = true
        defer { autoSwitching = false; loadingSourceOptions = false }
        let currentURL = effectiveSource?.url ?? shown.sourceURL
        triedSourceURLs.insert(currentURL)
        if !autoQueueBuilt {
            autoQueueBuilt = true
            autoCandidateQueue = orderedCandidateSources()
                .filter { !triedSourceURLs.contains($0.url) }
        }
        let title = shown.name
        while !autoCandidateQueue.isEmpty {
            let src = autoCandidateQueue.removeFirst()
            if triedSourceURLs.contains(src.url) { continue }
            loadingSourceOptions = true
            toolMessage = "\(message)，正在试源：\(src.name)…"
            guard let option = await Self.fetchOption(from: src, title: title),
                  let target = episodeURL(for: option) else {
                triedSourceURLs.insert(src.url)
                continue
            }
            // 不能用的地址直接跳过：非直链（分享页/网页）不试；
            // 直链先探测能不能通，通了才切换，避免切过去又黑屏等超时
            if CMSService.isDirectMedia(target) {
                guard await Net.speedMs(urlString: target, timeout: 6) != nil else {
                    triedSourceURLs.insert(src.url)
                    continue
                }
            } else if !target.hasPrefix("drpyplay://") {
                triedSourceURLs.insert(src.url)
                continue
            }
            // 找到能播的源：切换并自动播放，停止加载后面的源
            if !sourceOptions.contains(where: { $0.source.url == src.url }) {
                sourceOptions.append(option)
            }
            loadingSourceOptions = false
            switchSource(option)
            autoSource = true
            toolMessage = "\(message)，已自动切换到源：\(src.name)，自动播放"
            return
        }
        toolMessage = message + "（源列表的源都试过了，点播放器里的换线路/换源重试）"
    }

    private func playCurrent(resume: Bool, resumeAtOverride: Double? = nil) {
        guard let group = currentGroup, let ep = currentEpisode else { return }
        // 对齐：episodeIndex 越界时 currentEpisode 会退回第一集，
        // 这里把序号/线路/在播集名全部钉到实际要播的这一集，标题与高亮永不脱节
        let actualIndex = group.episodes.indices.contains(episodeIndex)
            ? episodeIndex
            : (group.episodes.firstIndex(where: { $0.id == ep.id }) ?? 0)
        episodeIndex = actualIndex
        episodePage = actualIndex / 20
        playingGroupIndex = groupIndex
        playingEpisodeIndex = actualIndex
        playingEpisodeName = ep.name
        var resumeAt: Double = resumeAtOverride ?? 0
        let recordID = "title|" + HistoryStore.titleKey(shown.name)
        if resume {
            // 同源记录优先；换源后按片名+集数找回上次进度续播
            let epDigits = ep.name.filter { $0.isNumber }
            let record = history.records.first(where: { $0.id == recordID })
                ?? history.records.first(where: {
                    $0.name == shown.name &&
                    ($0.episodeName == ep.name ||
                     (!epDigits.isEmpty && $0.episodeName.filter { $0.isNumber } == epDigits))
                })
            if let record = record, record.position > 5,
               record.duration == 0 || record.position < record.duration - 10 {
                resumeAt = record.position
            }
        }
        history.upsert(WatchRecord(
            id: recordID, vodID: shown.id, name: shown.name, pic: shown.pic,
            remarks: shown.remarks, episodeName: ep.name, episodeURL: ep.url,
            sourceName: effectiveSource?.name ?? shown.sourceName,
            sourceURL: effectiveSource?.url ?? shown.sourceURL,
            position: resumeAt, duration: 0, updatedAt: Date()))
        controller.onProgress = { [weak history] position, duration in
            history?.updateProgress(id: recordID, position: position, duration: duration)
        }
        controller.onFailure = { [self] message in
            // 自动换下一条没试过的线路
            let next = groups.indices.first { $0 != groupIndex && !triedGroups.contains($0) }
            if let next = next {
                triedGroups.insert(groupIndex)
                toolMessage = "\(message)，已自动切换线路"
                selectGroup(next)
            } else {
                // 当前源所有线路都不能播：自动检测可播源并切换播放
                Task { await autoSwitchToPlayableSource(message: message) }
            }
        }
        controller.onEnded = { [self] in
            // 自动下一集（设置→播放→自动连播，默认开）
            let autoNext = UserDefaults.standard.object(forKey: "cattv.playback.autoNext") as? Bool ?? true
            guard autoNext, let group = currentGroup,
                  playingEpisodeIndex + 1 < group.episodes.count else { return }
            toolMessage = "自动播放下一集"
            selectEpisode(playingEpisodeIndex + 1)
        }
        playingEpisodeName = ep.name
        controller.title = "\(shown.name) \(ep.name)"
        controller.load(urlString: ep.url, resumeAt: resumeAt)
        let activity = NSUserActivity(activityType: "app.cattv.ios.continueWatching")
        activity.title = "继续看 \(shown.name)"
        activity.isEligibleForSearch = true
        activity.isEligibleForPrediction = true
        activity.becomeCurrent()
        controller.updateNowPlaying(title: "\(shown.name) \(ep.name)")
        controller.loadDanmaku(sources: store.danmakuSources, title: shown.name, episode: ep.name)
        controller.onDanmakuToggle = { [self] on in
            if on && controller.danmakuItems.isEmpty {
                controller.loadDanmaku(sources: store.danmakuSources, title: shown.name, episode: ep.name)
            }
        }
        // 周期保存进度
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                saveProgress()
            }
        }
    }

    private func saveProgress() {
        guard let ep = currentEpisode else { return }
        let recordID = "title|" + HistoryStore.titleKey(shown.name)
        if controller.current > 0 {
            history.updateProgress(id: recordID, position: controller.current, duration: controller.duration)
        }
    }

    private func selectGroup(_ index: Int) {
        guard groups.indices.contains(index), index != groupIndex else { return }
        saveProgress()
        // 切线路播同一集：按实际在播集名/集数定位，不能只夹紧序号（线路集数/顺序不同会串集）
        let name = playingName
        groupIndex = index
        episodeIndex = locateEpisode(in: groups[index], name: name,
                                     fallbackIndex: playingEpisodeIndex)
        episodePage = episodeIndex / 20
        playCurrent(resume: false)
    }

    private func selectEpisode(_ index: Int) {
        guard let group = currentGroup, group.episodes.indices.contains(index),
              !isPlayingEpisode(group: group, index: index, episode: group.episodes[index])
              || episodeIndex != index else { return }
        saveProgress()
        episodeIndex = index
        episodePage = index / 20
        playCurrent(resume: true)
    }

    /// 一起看：观众跟随房主切到同一集（集名/集数定位，跨线路找）
    private func syncEpisode(named name: String) {
        for (gi, group) in groups.enumerated() {
            for (ei, ep) in group.episodes.enumerated()
            where Self.sameEpisode(ep.name, name) {
                if gi == playingGroupIndex && ei == playingEpisodeIndex
                    && !playingEpisodeName.isEmpty { return }
                saveProgress()
                groupIndex = gi
                episodeIndex = ei
                episodePage = ei / 20
                playCurrent(resume: false)
                return
            }
        }
    }

    /// 所有线路并行探测分辨率（取每条线路第一集 m3u8 清单）
    private func probeAllLines() {
        for group in groups {
            guard let first = group.episodes.first,
                  resolutionLabels[group.name] == nil && speedLabels[group.name] == nil
            else { continue }
            let name = group.name
            Task {
                async let label = ResolutionProbe.probe(urlString: first.url)
                async let ms = Net.speedMs(urlString: first.url)
                let (l, m) = await (label, ms)
                await MainActor.run {
                    // 分辨率与延迟分开存、分开显示（v3.4）
                    if let l = l { resolutionLabels[name] = l }
                    if let m = m { speedLabels[name] = "\(max(1, m))ms" }
                }
            }
        }
    }

    private func loadRelated() {
        guard let source = source else { return }
        Task {
            if let page = try? await CMSService.fetch(base: source.url, page: 1, categoryID: nil, keyword: nil) {
                await MainActor.run {
                    var seenTitles = Set<String>([HistoryStore.titleKey(shown.name)])
                    related = page.items.filter {
                        seenTitles.insert(HistoryStore.titleKey($0.name)).inserted
                    }
                }
            }
        }
    }
}

// MARK: - 简单播放页（直播 / 历史直达）

struct SimplePlayerView: View {
    var title: String
    var urlString: String
    var record: WatchRecord? = nil
    @EnvironmentObject var history: HistoryStore
    @Environment(\.presentationMode) var presentationMode
    @StateObject private var controller = PlayerController()
    @State private var fullscreen = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !fullscreen {
                PlayerSurface(
                    controller: controller, title: title,
                    onBack: { controller.stop(); presentationMode.wrappedValue.dismiss() },
                    onFullscreen: { fullscreen.toggle() },
                    isFullscreen: fullscreen)
            }
        }
        .navigationBarHidden(true)
        .fullScreenCover(isPresented: $fullscreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                PlayerSurface(
                    controller: controller, title: title,
                    onBack: { fullscreen = false },
                    onFullscreen: { fullscreen = false },
                    isFullscreen: true)
            }
            .preferredColorScheme(.dark)
        }
        .onAppear {
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: true)
            var resumeAt: Double = 0
            if let record = record {
                history.upsert(record)
                if record.position > 5, record.duration == 0 || record.position < record.duration - 10 {
                    resumeAt = record.position
                }
                let recordID = record.id
                controller.onProgress = { [weak history] position, duration in
                    history?.updateProgress(id: recordID, position: position, duration: duration)
                }
            }
            controller.load(urlString: urlString, resumeAt: resumeAt)
        }
        .onDisappear {
            guard !fullscreen else { return }
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: false)
            if let record = record, controller.current > 0 {
                history.updateProgress(id: record.id, position: controller.current, duration: controller.duration)
            }
            controller.onProgress = nil
            controller.stop()
        }
    }
}


extension PlayerController {
    static let playerHTML = ##"""
<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<style>
*{margin:0;padding:0;box-sizing:border-box;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none;touch-action:manipulation}
:root{--accent:#29d98c}
html,body{width:100%;height:100%;background:#000;overflow:hidden;font-family:-apple-system,"PingFang SC",sans-serif;color:#fff}
#wrap{position:relative;width:100%;height:100%;background:#000}
video{width:100%;height:100%;object-fit:contain;background:#000;display:block;-webkit-touch-callout:none;-webkit-user-select:none;user-select:none}
video::-webkit-media-controls{display:none!important}
video::-webkit-media-controls-enclosure{display:none!important}
#danmakuCanvas{position:absolute;left:0;top:0;width:100%;height:100%;z-index:3;pointer-events:none}
.bar{position:absolute;left:0;right:0;z-index:5;transition:opacity .25s}
#top{top:0;display:flex;align-items:center;gap:10px;padding:12px 118px 22px 16px;
 background:linear-gradient(rgba(0,0,0,.55),transparent)}
#back{font-size:30px;line-height:1;padding:2px 10px 6px 0;cursor:pointer}
#title{flex:1;font-size:16px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;opacity:.95}
.btn{flex:0 0 auto;gap:5px;font-size:14px;padding:8px 11px;min-height:38px;display:flex;align-items:center;cursor:pointer;opacity:.95;white-space:nowrap;border-radius:19px;background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);-webkit-backdrop-filter:blur(10px) saturate(150%);backdrop-filter:blur(10px) saturate(150%)}
#cast{display:none}
.btn:active{background:rgba(255,255,255,.22)}
#bottom{bottom:0;padding:26px 16px 8px;background:linear-gradient(transparent,rgba(0,0,0,.6))}
#progress{width:100%;height:22px;-webkit-appearance:none;appearance:none;background:transparent;cursor:pointer}
#progress::-webkit-slider-runnable-track{height:3px;background:linear-gradient(to right,var(--accent) var(--fill,0%),rgba(255,255,255,.35) var(--fill,0%));border-radius:2px}
#progress::-webkit-slider-thumb{-webkit-appearance:none;width:15px;height:15px;border-radius:50%;background:var(--accent);margin-top:-6px;box-shadow:0 1px 4px rgba(0,0,0,.6)}
#row{display:flex;align-items:center;gap:6px}
#play,#time{background:none;border:none;-webkit-backdrop-filter:none;backdrop-filter:none}
.seekTip{position:absolute;top:50%;transform:translateY(-50%);z-index:7;background:rgba(0,0,0,.5);border:1px solid rgba(255,255,255,.25);border-radius:20px;padding:10px 16px;font-size:15px;display:none;pointer-events:none}
#seekBack{left:12%}#seekFwd{right:12%}
#gestureTip{position:absolute;left:50%;top:42%;transform:translate(-50%,-50%);z-index:7;background:rgba(0,0,0,.55);border-radius:14px;padding:12px 20px;font-size:17px;display:none;white-space:nowrap;pointer-events:none;text-align:center}
#pip{margin-left:2px}
#full{min-width:44px;justify-content:center;font-size:20px}
#play{font-size:19px;width:44px;text-align:center}
#time{font-size:14px;opacity:.9;margin-right:auto;white-space:nowrap}
#spinner{position:absolute;left:50%;top:50%;width:44px;height:44px;margin:-22px 0 0 -22px;z-index:4;
 border:4px solid rgba(255,255,255,.25);border-top-color:var(--accent);border-radius:50%;animation:spin 0.9s linear infinite;display:none}
@keyframes spin{to{transform:rotate(360deg)}}
#speedMenu{position:absolute;right:150px;bottom:86px;z-index:6;background:rgba(20,22,28,.96);border-radius:12px;
 padding:6px 0;display:none;min-width:96px}
#speedMenu div{padding:10px 20px;font-size:15px;text-align:center;cursor:pointer}
#speedMenu div.on{color:var(--accent)}
#pictureMenu{position:absolute;right:0;top:0;bottom:0;width:230px;z-index:9;background:rgba(22,24,30,.97);display:none;padding:18px 14px}
.pmTitle{font-size:16px;font-weight:600;padding:2px 6px 16px;border-bottom:1px solid rgba(255,255,255,.12);display:flex;justify-content:space-between}
#pmClose{cursor:pointer;opacity:.8;padding:0 4px}
.pmItem{font-size:15px;padding:14px 12px;margin-top:8px;border-radius:10px;cursor:pointer;display:flex;justify-content:space-between}
.pmItem.on{background:rgba(41,217,140,.18);color:var(--accent)}
@media (max-width:640px){#pictureMenu{width:180px}}
.hidden{opacity:0;pointer-events:none}
/* 手机窄屏：控件缩小、底栏可横滑、标题不被一起看/投屏压住 */
@media (max-width:640px){
 #top{padding:10px 238px 18px 12px;gap:6px}
 #title{font-size:14px}
 #back{font-size:24px;padding-right:4px}
 #bottom{padding:20px 10px 6px}
 #row{gap:0;overflow-x:auto;-webkit-overflow-scrolling:touch;scrollbar-width:none}
 #row::-webkit-scrollbar{display:none}
 .btn{font-size:12px;padding:7px 7px;min-height:34px}
 #episodes,#picture,#lock,#pip{font-size:11px;padding:7px 6px}
 #lock span{display:none}
 #play{font-size:16px;width:36px}
 #time{font-size:12px}
 #full{min-width:38px;font-size:17px}
}
.off{opacity:.45}
#rateTip{position:absolute;left:50%;top:18%;transform:translateX(-50%);z-index:7;background:rgba(0,0,0,.55);border:1px solid var(--accent);border-radius:20px;padding:8px 18px;font-size:15px;display:none;white-space:nowrap}
/* 锁定后左中悬浮解锁键：液态玻璃圆形图标，不再用黑底文字圆钮 */
#unlock{position:absolute;left:18px;top:50%;transform:translateY(-50%);z-index:8;
 width:48px;height:48px;min-height:48px;padding:0;border-radius:50%;
 align-items:center;justify-content:center;color:rgba(255,255,255,.95);
 background:linear-gradient(135deg,rgba(255,255,255,.28),rgba(255,255,255,.08) 55%,rgba(255,255,255,.16));
 border:1px solid rgba(255,255,255,.45);
 -webkit-backdrop-filter:blur(14px) saturate(160%);backdrop-filter:blur(14px) saturate(160%);
 box-shadow:0 8px 24px rgba(0,0,0,.35),inset 0 1px 0 rgba(255,255,255,.55),inset 0 -8px 16px rgba(255,255,255,.08);
 opacity:.92;transition:opacity .3s,transform .15s;animation:unlockIn .25s ease-out}
#unlock svg{width:22px;height:22px;filter:drop-shadow(0 1px 2px rgba(0,0,0,.45))}
#unlock:active{opacity:1;transform:translateY(-50%) scale(.94);background:rgba(255,255,255,.28)}
@keyframes unlockIn{from{opacity:0;transform:translateY(-50%) scale(.8)}to{opacity:.92;transform:translateY(-50%) scale(1)}}
</style></head><body>
<div id="wrap">
<video id="v" playsinline webkit-playsinline x-webkit-airplay="allow" preload="auto"></video>
<div id="spinner"></div>
<div id="rateTip">2x 快进中</div>
<div class="seekTip" id="seekBack">&#9194; 10秒</div>
<div class="seekTip" id="seekFwd">10秒 &#9193;</div>
<div id="gestureTip"></div>
<div class="btn" id="unlock" style="display:none" role="button" aria-label="解锁" title="解锁"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M8 11V7a4 4 0 0 1 7.7-1.5"/><rect x="5" y="11" width="14" height="9" rx="2.5"/><circle cx="12" cy="15.5" r="1.4" fill="currentColor" stroke="none"/></svg></div>
<div class="bar" id="top">
  <div id="back">&#8249;</div>
  <div id="title"></div>
  <div class="btn" id="cast">&#128225; 投屏</div>
</div>
<div class="bar" id="bottom">
  <input id="progress" type="range" min="0" max="1000" value="0">
  <div id="row">
    <div class="btn" id="play">&#10073;&#10073;</div>
    <div id="time">00:00 / 00:00</div>
    <div class="btn" id="episodes">选集</div>
    <div class="btn" id="picture">画面</div>
    <div class="btn" id="lock"><svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M8 11V7a4 4 0 0 1 8 0v4"/><rect x="5" y="11" width="14" height="9" rx="2.5"/><circle cx="12" cy="15.5" r="1.4" fill="currentColor" stroke="none"/></svg><span>锁定</span></div>
    <div class="btn" id="pip">小窗</div>
    <div class="btn" id="speed">倍速</div>
    <div class="btn" id="lines">线路</div>
    <div class="btn" id="danmaku"><svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><rect x="2.5" y="5" width="19" height="14" rx="3"/><path d="M6 9.5h7M11 13h7M6 16.5h5"/></svg><span>弹幕</span></div>
    <div class="btn" id="full">&#9974;</div>
  </div>
</div>
<div id="speedMenu"></div>
<div id="pictureMenu"><div class="pmTitle">画面<span id="pmClose">&#10005;</span></div>
<div class="pmItem" data-mode="contain">适应<span class="pmCheck"></span></div>
<div class="pmItem" data-mode="cover">填充<span class="pmCheck"></span></div>
<div class="pmItem" data-mode="fill">拉伸<span class="pmCheck"></span></div></div>
</div>
<script>
var v=document.getElementById('v'),wrap=document.getElementById('wrap');
var topBar=document.getElementById('top'),bottomBar=document.getElementById('bottom');
var playBtn=document.getElementById('play'),timeEl=document.getElementById('time');
var progress=document.getElementById('progress'),spinner=document.getElementById('spinner');
var titleEl=document.getElementById('title'),speedBtn=document.getElementById('speed');
var danmakuBtn=document.getElementById('danmaku'),speedMenu=document.getElementById('speedMenu');
var rateTip=document.getElementById('rateTip');
var gestureTip=document.getElementById('gestureTip');
var danmakuIcon='<svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><rect x="2.5" y="5" width="19" height="14" rx="3"/><path d="M6 9.5h7M11 13h7M6 16.5h5"/></svg>';
var seeking=false,hideTimer=null,danmakuOn=true,lastPost=0;
function post(type,extra){
  var msg=Object.assign({type:type,current:v.currentTime||0,
    duration:isFinite(v.duration)?v.duration:0,playing:!v.paused},extra||{});
  if(window.webkit&&window.webkit.messageHandlers.player)
    window.webkit.messageHandlers.player.postMessage(msg);
}
function fmt(s){
  if(!isFinite(s)||s<0)s=0;s=Math.floor(s);
  var h=Math.floor(s/3600),m=Math.floor(s%3600/60),sec=s%60;
  var mm=(m<10?'0':'')+m,ss=(sec<10?'0':'')+sec;
  return h>0?h+':'+mm+':'+ss:mm+':'+ss;
}
function hideControls(){
  topBar.classList.add('hidden');bottomBar.classList.add('hidden');
  speedMenu.style.display='none';post('controls',{visible:false});
}
function showControls(){
  if(locked)return;
  topBar.classList.remove('hidden');bottomBar.classList.remove('hidden');
  post('controls',{visible:true});
  clearTimeout(hideTimer);
  hideTimer=setTimeout(function(){ if(!v.paused)hideControls(); },3500);
}
function updateUI(){
  playBtn.innerHTML=v.paused?'&#9654;':'&#10073;&#10073;';
  timeEl.textContent=fmt(v.currentTime)+' / '+fmt(v.duration);
  if(!seeking&&isFinite(v.duration)&&v.duration>0){
    var ratio=v.currentTime/v.duration;
    progress.value=Math.round(ratio*1000);
    progress.style.setProperty('--fill',(ratio*100)+'%');
  }
}
var lastUI=0;
v.addEventListener('timeupdate',function(){
  var nowUI=Date.now();
  if(nowUI-lastUI>250||v.paused){lastUI=nowUI;updateUI();}
  var now=Date.now();
  if(now-lastPost>500){lastPost=now;post('time');}
});
v.addEventListener('play',function(){updateUI();post('state');showControls();});
v.addEventListener('pause',function(){updateUI();post('state');showControls();});
v.addEventListener('waiting',function(){spinner.style.display='block';post('loading');});
v.addEventListener('playing',function(){spinner.style.display='none';post('ready');});
v.addEventListener('canplay',function(){spinner.style.display='none';});
v.addEventListener('ended',function(){updateUI();post('ended');});
v.addEventListener('error',function(){spinner.style.display='none';post('error');},true);
v.addEventListener('durationchange',updateUI);
progress.addEventListener('input',function(){
  seeking=true;
  var ratio=progress.value/1000;
  progress.style.setProperty('--fill',(ratio*100)+'%');
  if(isFinite(v.duration))timeEl.textContent=fmt(ratio*v.duration)+' / '+fmt(v.duration);
});
progress.addEventListener('change',function(){
  if(isFinite(v.duration)&&v.duration>0)v.currentTime=progress.value/1000*v.duration;
  seeking=false;showControls();
});
playBtn.onclick=function(){v.paused?v.play():v.pause();};
document.getElementById('back').onclick=function(){post('back');};
document.getElementById('lines').onclick=function(){post('lines');};
document.getElementById('cast').onclick=function(){
  if(v.webkitShowPlaybackTargetPicker)v.webkitShowPlaybackTargetPicker();
};
document.getElementById('pip').onclick=function(){
  if(v.webkitSetPresentationMode)v.webkitSetPresentationMode('picture-in-picture');
};
document.getElementById('full').onclick=function(){
  post('fullscreen');
};
document.getElementById('episodes').onclick=function(){post('episodes');showControls();};
var pictureMode='contain';
function applyPictureFill(){
  v.style.objectFit=pictureMode;
  document.getElementById('picture').textContent='画面';
  Array.prototype.forEach.call(document.querySelectorAll('.pmItem'),function(d){
    var on=d.getAttribute('data-mode')===pictureMode;
    d.classList.toggle('on',on);
    d.querySelector('.pmCheck').textContent=on?'\u2713':'';
  });
}
document.getElementById('picture').onclick=function(){
  var m=document.getElementById('pictureMenu');
  m.style.display=m.style.display==='block'?'none':'block';
  showControls();
};
document.getElementById('pmClose').onclick=function(){
  document.getElementById('pictureMenu').style.display='none';
};
Array.prototype.forEach.call(document.querySelectorAll('.pmItem'),function(d){
  d.onclick=function(){
    pictureMode=d.getAttribute('data-mode');
    applyPictureFill();
    document.getElementById('pictureMenu').style.display='none';
    showControls();
  };
});
window.__setFill=function(on){
  pictureMode=on?'cover':'contain';
  applyPictureFill();
};
var locked=false;
function setLocked(on){
  locked=on;
  document.getElementById('unlock').style.display=on?'flex':'none';
  if(on){hideControls();}else{showControls();}
}
document.getElementById('lock').onclick=function(){setLocked(true);};
document.getElementById('unlock').onclick=function(){setLocked(false);};
window.__setEpisodesVisible=function(show){
  document.getElementById('episodes').style.display=show?'flex':'none';
};
function syncDanmakuBtn(){
  danmakuBtn.classList.toggle('off',!danmakuOn);
  danmakuBtn.innerHTML=danmakuIcon+'<span>'+(danmakuOn?'弹幕开':'弹幕关')+'</span>';
}
danmakuBtn.addEventListener('click',function(e){
  e.stopPropagation();
  post('danmakuSettings');
  showControls();
});
var rates=[0.5,0.75,1,1.25,1.5,2,3];
rates.forEach(function(r){
  var d=document.createElement('div');
  d.textContent=r+'x';d.dataset.rate=r;
  d.onclick=function(){window.__setRate(r);speedMenu.style.display='none';};
  speedMenu.appendChild(d);
});
var targetRate=1;
function bufferedAhead(){
  try{
    for(var i=0;i<v.buffered.length;i++){
      if(v.currentTime>=v.buffered.start(i)-0.5&&v.currentTime<=v.buffered.end(i))
        return Math.max(0,v.buffered.end(i)-v.currentTime);
    }
  }catch(e){}
  return 0;
}
function applyRate(){
  var eff=targetRate;
  if(targetRate>=2&&!v.paused){
    var ahead=bufferedAhead();
    // 3x 需要约 30 秒缓冲才流畅；缓冲不足先降到能流畅播的速度，缓冲够了自动升回
    if(ahead<targetRate*10){
      eff=Math.max(1,Math.min(targetRate,ahead/6));
      eff=Math.round(eff*4)/4;
      if(eff<1)eff=1;
    }
  }
  try{v.preservesPitch=true;v.webkitPreservesPitch=true;}catch(e){} // 快进/倍速保持原声调，声音不变
  if(Math.abs(v.playbackRate-eff)>0.01)v.playbackRate=eff;
}
setInterval(applyRate,1000);
v.addEventListener('waiting',applyRate);
v.addEventListener('stalled',applyRate);
v.addEventListener('playing',applyRate);
v.addEventListener('canplaythrough',applyRate);
speedBtn.onclick=function(){
  speedMenu.style.display=speedMenu.style.display==='block'?'none':'block';
  Array.prototype.forEach.call(speedMenu.children,function(d){
    d.classList.toggle('on',parseFloat(d.dataset.rate)===targetRate);
  });
};
document.addEventListener('contextmenu',function(e){e.preventDefault();});
document.addEventListener('selectstart',function(e){e.preventDefault();});
var pressTimer=null,pressing=false,pressX=0,pressY=0,rateBeforePress=1,wasPausedBeforePress=false,suppressClickUntil=0;
// PandaTv 手势：长按临时 2 倍速，松手恢复
function cancelPressTimer(){if(pressTimer){clearTimeout(pressTimer);pressTimer=null;}}
var gesture=null; // {kind:'seek'|'volume'|'brightness',startTime,startVol,startBright,target}
var brightness=1;
function showGestureTip(text){
  gestureTip.textContent=text;gestureTip.style.display='block';
}
function hideGestureTip(){gestureTip.style.display='none';}
wrap.addEventListener('touchstart',function(e){
  if(locked||e.target!==v||pressing)return;
  var t=e.touches[0];pressX=t.clientX;pressY=t.clientY;gesture=null;
  cancelPressTimer();
  pressTimer=setTimeout(function(){
    pressTimer=null;pressing=true;
    wasPausedBeforePress=v.paused;
    rateBeforePress=targetRate;
    if(v.paused)v.play();
    targetRate=2;applyRate();
    rateTip.textContent='2x 快进中';
    rateTip.style.display='block';
  },450);
},{passive:true});
wrap.addEventListener('touchmove',function(e){
  var t=e.touches[0];
  if(pressing)return; // 长按倍速期间不做其他手势
  var dx=t.clientX-pressX,dy=t.clientY-pressY;
  if(!gesture){
    if(Math.abs(dx)<14&&Math.abs(dy)<14)return;
    cancelPressTimer();
    if(Math.abs(dx)>=Math.abs(dy)){
      gesture={kind:'seek',startTime:v.currentTime||0,target:v.currentTime||0};
    }else if(pressX<wrap.clientWidth/2){
      gesture={kind:'brightness',startBright:brightness};
    }else{
      gesture={kind:'volume',startVol:v.volume};
    }
  }
  if(gesture.kind==='seek'){
    // 横滑预览进度：整屏宽约 90 秒，松手才跳转
    var dur=isFinite(v.duration)?v.duration:0;
    var delta=dx/wrap.clientWidth*90;
    gesture.target=Math.max(0,Math.min(dur||gesture.startTime+delta,gesture.startTime+delta));
    showGestureTip(fmt(gesture.target)+' / '+fmt(dur)+'\n'+(delta>=0?'+':'')+Math.round(delta)+'秒');
    gestureTip.style.whiteSpace='pre-line';
  }else if(gesture.kind==='brightness'){
    brightness=Math.max(0.2,Math.min(1.4,gesture.startBright-dy/220));
    v.style.filter='brightness('+brightness+')';
    showGestureTip('亮度 '+Math.round((brightness-0.2)/1.2*100)+'%');
  }else{
    v.volume=Math.max(0,Math.min(1,gesture.startVol-dy/220));
    showGestureTip('音量 '+Math.round(v.volume*100)+'%');
  }
},{passive:true});
function endPress(){
  cancelPressTimer();
  if(gesture){
    if(gesture.kind==='seek'&&Math.abs(gesture.target-(v.currentTime||0))>0.5){
      v.currentTime=gesture.target;showControls();
    }
    gesture=null;hideGestureTip();
    suppressClickUntil=Date.now()+500;
    return;
  }
  if(!pressing)return;
  pressing=false;
  targetRate=rateBeforePress;applyRate();
  if(wasPausedBeforePress)v.pause();
  rateTip.style.display='none';
  suppressClickUntil=Date.now()+500;
}
wrap.addEventListener('touchend',endPress,{passive:true});
wrap.addEventListener('touchcancel',endPress,{passive:true});
var lastTap=0,tapTimer=null;
function flashSeekTip(id){
  var el=document.getElementById(id);
  el.style.display='block';
  setTimeout(function(){el.style.display='none';},550);
}
wrap.addEventListener('click',function(e){
  if(locked)return;
  if(Date.now()<suppressClickUntil)return;
  if(e.target!==v)return;
  var now=Date.now();
  if(now-lastTap<300){
    // 双击左右快退/快进 10 秒，中间暂停/继续
    clearTimeout(tapTimer);tapTimer=null;lastTap=0;
    var x=e.clientX/wrap.clientWidth;
    if(x<0.4){v.currentTime=Math.max(0,v.currentTime-10);flashSeekTip('seekBack');}
    else if(x>0.6){v.currentTime=v.currentTime+10;flashSeekTip('seekFwd');}
    else v.paused?v.play():v.pause();
    showControls();
  }else{
    // 轻点显隐控制栏（等一下确认不是双击，避免闪烁）
    lastTap=now;
    tapTimer=setTimeout(function(){
      tapTimer=null;
      if(topBar.classList.contains('hidden'))showControls();
      else hideControls();
    },300);
  }
});
window.__load=function(url,resume,rate,title,showBack,showLines,dm){
  titleEl.textContent=title||'';
  document.getElementById('back').style.display=showBack?'block':'none';
  document.getElementById('lines').style.display=showLines?'block':'none';
  danmakuOn=dm!==false;
  dmActive=[];dmNext=0;dmLastTime=-1;dmDirty=true;
  pressing=false;gesture=null;hideGestureTip();
  rateTip.style.display='none';
  syncDanmakuBtn();
  spinner.style.display='block';
  applyPictureFill();
  v.preload='auto';
  v.src=url;
  targetRate=rate||1;applyRate();
  speedBtn.textContent=(rate&&rate!==1)?rate+'x':'倍速';
  var onMeta=function(){
    v.removeEventListener('loadedmetadata',onMeta);
    if(resume>5&&isFinite(v.duration)&&resume<v.duration-5)v.currentTime=resume;
    updateUI();
  };
  v.addEventListener('loadedmetadata',onMeta);
  var p=v.play();
  if(p&&p.catch)p.catch(function(){spinner.style.display='none';updateUI();showControls();});
  showControls();
};
window.__setTitle=function(t){titleEl.textContent=t||'';};
window.__setAccent=function(hex){
  if(hex)document.documentElement.style.setProperty('--accent',hex);
};
window.__setLinesVisible=function(show){
  document.getElementById('lines').style.display=show?'block':'none';
};
window.__play=function(){v.play();};
window.__pause=function(){v.pause();};
window.__stop=function(){dmItems=[];dmActive=[];dmDirty=true;try{v.pause();v.removeAttribute('src');v.load();}catch(e){}};
window.__seek=function(t){if(isFinite(v.duration))v.currentTime=Math.max(0,Math.min(t,v.duration));else v.currentTime=Math.max(0,t);};
window.__setRate=function(r){
  targetRate=r;applyRate();
  speedBtn.textContent=r===1?'倍速':r+'x';
  post('rate',{rate:r});
};
window.__setDanmaku=function(on){
  danmakuOn=!!on;syncDanmakuBtn();
  dmDirty=true;dmLastTime=-1;dmStart();
};
window.__fullscreen=function(){
  post('fullscreen');
};
window.__pip=function(){
  if(v.webkitSetPresentationMode)v.webkitSetPresentationMode('picture-in-picture');
};
// ===== 弹幕引擎（网页层 canvas，与 video 同层，video 时间直接驱动）=====
// 参考 PandaTv 的 danmu.js 路线：弹幕位置由 video.currentTime 算出，
// 暂停自动冻结、倍速自动跟随、seek 重置窗口，不经原生桥所以不抖。
var dmCanvas=document.createElement('canvas');
dmCanvas.id='danmakuCanvas';
wrap.insertBefore(dmCanvas,document.getElementById('spinner'));
var dmCtx=dmCanvas.getContext('2d');
var dmSettings={fontSize:15,opacity:1,area:0.5,speed:8,colorMode:'original',blockWords:[]};
var dmItems=[];        // [{t,text,color,mode,w}] 按时间排序
var dmActive=[];       // 在屏弹幕 [{item,lane}]
var dmNext=0;          // 下一条待发射下标
var dmLastTime=-1;     // 上一帧 video 时间（seek 检测）
var dmDirty=true;      // 暂停时只重绘一次
var dmDrawnTime=-999;  // 上次实际绘制的 video 时间
var dmRaf=0;
var dmPalette=['#FF6B9D','#FFD93D','#6BCBFF','#95E06C','#C39BFF','#FF9F68'];
function dmHash(s){var h=0;for(var i=0;i<s.length;i++){h=(h*31+s.charCodeAt(i))|0;}return Math.abs(h);}
function dmColor(item){
  if(dmSettings.colorMode==='white')return '#ffffff';
  var c=item.color;
  if(dmSettings.colorMode==='colorful'&&(c===0xFFFFFF||c===0))
    return dmPalette[dmHash(item.text)%dmPalette.length];
  return '#'+('000000'+c.toString(16)).slice(-6);
}
function dmFont(){return '500 '+dmSettings.fontSize+'px -apple-system,"PingFang SC",sans-serif';}
function dmLaneHeight(){return Math.max(22,dmSettings.fontSize+11);}
function dmLaneCount(h){
  var usable=Math.max(120,h*dmSettings.area);
  return Math.max(4,Math.floor(usable/dmLaneHeight()));
}
function dmResize(){
  var w=wrap.clientWidth,h=wrap.clientHeight;
  var dpr=Math.min(2,window.devicePixelRatio||1);
  if(dmCanvas.width!==Math.round(w*dpr)||dmCanvas.height!==Math.round(h*dpr)){
    dmCanvas.width=Math.round(w*dpr);dmCanvas.height=Math.round(h*dpr);
    dmDirty=true;
  }
  dmCtx.setTransform(dpr,0,0,dpr,0,0);
  return {w:w,h:h};
}
// 弹幕在时刻 t 的 x（滚动弹幕）：speed 秒走完 屏宽+自身宽
function dmX(item,t,W){
  if(item.mode===4||item.mode===5)return (W-item.w)/2;
  return W-((t-item.t)/dmSettings.speed)*(W+item.w);
}
function dmReset(t){
  // seek/切集后重建窗口：只保留最近 speed 秒内、且还没走完的
  dmActive=[];
  var lo=0,hi=dmItems.length;
  while(lo<hi){var mid=(lo+hi)>>1;if(dmItems[mid].t<=t)lo=mid+1;else hi=mid;}
  dmNext=lo;
  var W=wrap.clientWidth;
  var start=lo-1;
  while(start>=0&&t-dmItems[start].t<dmSettings.speed)start--;
  for(var i=start+1;i<lo;i++){
    if(dmActive.length>=90)break;
    dmSpawn(dmItems[i],t,W,true);
  }
  dmDirty=true;
}
function dmSpawn(item,t,W,fromReset){
  if(dmSettings.blockWords.length){
    for(var b=0;b<dmSettings.blockWords.length;b++)
      if(item.text.indexOf(dmSettings.blockWords[b])>=0)return;
  }
  var lanes=dmLaneCount(wrap.clientHeight);
  var x=dmX(item,t,W);
  // 同轨防重叠：找一条当前区间不与已有弹幕相交的轨道（留 24px 间距）
  // 速度只取决于自身宽度，宽弹幕更快，入轨时再查一次追尾：
  // 若新弹幕会在旧弹幕离场前追上，也算冲突
  var lane=-1;
  for(var l=0;l<lanes;l++){
    var ok=true;
    for(var i=0;i<dmActive.length;i++){
      var a=dmActive[i];
      if(a.lane!==l)continue;
      var ax=dmX(a.item,t,W);
      if(x<a.x2+24&&ax<x+item.w+24){ok=false;break;}
      if(item.mode!==4&&item.mode!==5&&a.item.mode!==4&&a.item.mode!==5){
        var vNew=(W+item.w)/dmSettings.speed,vOld=(W+a.item.w)/dmSettings.speed;
        if(vNew>vOld&&ax+ a.item.w<x){
          var catchIn=(x-(ax+a.item.w))/(vNew-vOld);
          var oldExitIn=(ax+a.item.w)/vOld;
          if(catchIn<oldExitIn){ok=false;break;}
        }
      }
    }
    if(ok){lane=l;break;}
  }
  if(lane<0)return; // 没空轨就丢弃这条（宁可少一条，不重叠）
  dmActive.push({item:item,lane:lane,x2:x+item.w});
}
function dmFrame(){
  dmRaf=requestAnimationFrame(dmFrame);
  var size=dmResize(),W=size.w,H=size.h;
  if(!danmakuOn||!dmItems.length){
    if(dmDirty){dmCtx.clearRect(0,0,W,H);dmDirty=false;}
    dmLastTime=v.currentTime||0;
    return;
  }
  var t=v.currentTime||0;
  // seek 检测：时间倒退或跳变超过 1.5 秒（倍速帧间增量远小于此）
  if(dmLastTime<0||t<dmLastTime-0.3||t-dmLastTime>1.5)dmReset(t);
  dmLastTime=t;
  if(v.paused&&!dmDirty&&t===dmDrawnTime)return; // 暂停冻结：画过一次就不再重绘（seek 后 t 变了会重绘）
  // 发射到期弹幕
  var spawned=0;
  while(dmNext<dmItems.length&&dmItems[dmNext].t<=t){
    var item=dmItems[dmNext++];
    if(t-item.t>1)continue; // 迟到太久的不补发
    if(dmActive.length<90&&spawned<40){dmSpawn(item,t,W,false);spawned++;}
  }
  // 绘制
  dmCtx.clearRect(0,0,W,H);
  dmCtx.globalAlpha=dmSettings.opacity;
  dmCtx.font=dmFont();
  dmCtx.textBaseline='top';
  dmCtx.shadowColor='rgba(0,0,0,.65)';
  dmCtx.shadowBlur=3;
  dmCtx.shadowOffsetY=1;
  var lh=dmLaneHeight();
  var keep=[];
  for(var i=0;i<dmActive.length;i++){
    var a=dmActive[i],it=a.item;
    if(t-it.t>=dmSettings.speed)continue;
    var x=dmX(it,t,W);
    if(it.mode!==4&&it.mode!==5&&x+it.w<0)continue;
    a.x2=x+it.w;
    var y=it.mode===4?(H-(a.lane+1)*lh):(12+a.lane*lh);
    dmCtx.fillStyle=dmColor(it);
    dmCtx.fillText(it.text,x,y);
    keep.push(a);
  }
  dmActive=keep;
  dmDrawnTime=t;
  dmCtx.globalAlpha=1;
  dmCtx.shadowBlur=0;
  dmDirty=false;
}
function dmStart(){if(!dmRaf)dmRaf=requestAnimationFrame(dmFrame);}
window.__setDanmakuItems=function(rows){
  dmCtx.font=dmFont();
  dmItems=(rows||[]).map(function(r){
    return {t:r[0],text:r[1],color:r[2],mode:r[3],w:dmCtx.measureText(r[1]).width};
  });
  dmLastTime=-1; // 下一帧按当前时间重建窗口
  dmDirty=true;
  dmStart();
};
window.__setDanmakuSettings=function(s){
  if(!s)return;
  var fontChanged=s.fontSize&&s.fontSize!==dmSettings.fontSize;
  for(var k in s)dmSettings[k]=s[k];
  if(fontChanged){ // 字号变了重测宽度并重建窗口
    dmCtx.font=dmFont();
    for(var i=0;i<dmItems.length;i++)dmItems[i].w=dmCtx.measureText(dmItems[i].text).width;
    dmLastTime=-1;
  }
  dmDirty=true;
  dmStart();
};
showControls();
</script></body></html>

"""##
}
