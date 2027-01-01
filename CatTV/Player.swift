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
    private var lastTerminateReload = Date.distantPast
    private var terminateReloadCount = 0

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

    /// 网页进程被系统因内存回收杀掉时自动重建播放页并续播，
    /// 不闪退/不白屏回首页（手机内存紧时常见）
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !stopped, !lastURLString.isEmpty else { return }
        // 防重建循环：短时间反复被杀时不再反复重载闪屏，最多续播 3 次
        if Date().timeIntervalSince(lastTerminateReload) < 10 {
            terminateReloadCount += 1
            if terminateReloadCount > 3 { return }
        } else { terminateReloadCount = 0 }
        lastTerminateReload = Date()
        pageReady = false
        let resume = current > 5 ? current : lastResumeAt
        load(urlString: lastURLString, resumeAt: resume)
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
        if allowAdFilter, removeAds, HLSAdFilter.looksLikeHLS(trimmed.lowercased()) {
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
            || HLSAdFilter.looksLikeHLS(trimmed.lowercased())
        ensurePage(referer: effectiveReferer)
        pendingLoad = { [weak self] in
            guard let self = self, !self.stopped else { return }
            if isMedia {
                // __load 不存在（脚本中途出错）时直接给 video 设 src 兜底，保证能播
                self.js("if(window.__load){window.__load(\(Self.jsString(url.absoluteString)), \(resumeAt), "
                        + "\(self.rate), \(Self.jsString(self.title)), "
                        + "\(self.showBack), \(self.showLines), \(self.danmakuOn));}"
                        + "else{var vv=document.getElementById('v');"
                        + "if(vv){vv.src=\(Self.jsString(url.absoluteString));vv.load();vv.play();}}"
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
            guard let self = self, !self.stopped else { return }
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
        guard !stopped else { return }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        js("window.__seek(\(target))")
        current = target
    }

    func seek(by delta: Double) { seek(to: current + delta) }

    func setRate(_ newRate: Float) {
        guard !stopped else { return }
        rate = newRate
        js("window.__setRate(\(newRate))")
    }

    func startPiP() {
        guard !stopped else { return }
        js("window.__pip()")
    }

    func stop() {
        // 退出播放页彻底停声
        stopped = true
        loadGeneration += 1
        watchdog?.cancel(); watchdog = nil
        pendingLoad = nil
        onProgress?(current, duration)
        onFailure = nil
        onEnded = nil
        onBackRequest = nil
        onLinesRequest = nil
        onFullscreenRequest = nil
        onEpisodesRequest = nil
        lastURLString = ""
        pageReady = false
        danmakuGeneration += 1
        // 不只依赖 __stop：脚本中途出错时 __stop 可能不存在或先抛错，
        // 直接对 video 暂停/静音/清 src/退 PiP 兜底，保证返回即停声。
        // PiP 小窗开着时只 pause 不够，系统 PiP 会在后台继续出声，必须退回 inline。
        js("try{var vv=document.getElementById('v');"
           + "if(vv){vv.pause();vv.muted=true;"
           + "if(vv.webkitSetPresentationMode)vv.webkitSetPresentationMode('inline');"
           + "vv.removeAttribute('src');vv.load();}}catch(e){}"
           + "try{window.__stop&&window.__stop();}catch(e){}")
        // 硬停：JS 是异步的，页面被移除后可能根本不执行，后退就会残声。
        // 直接停加载并换空白页，媒体会话随页面销毁，声音必停。
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        isPlaying = false
        isLoading = false
        // 远程控制（锁屏/耳机）不能在退出后把已停的播放器重新拉起来
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 弹幕网页层同步（渲染在播放器 HTML 的 canvas 里，video 时间直接驱动）

    /// 把当前弹幕数据注入网页层（紧凑数组 [time, text, color, mode]，几千条也不大）
    func pushDanmakuItems() {
        guard pageReady else { return }
        let source = danmakuItems.filter { $0.time.isFinite && $0.time >= 0 }
        let capped: [DanmakuItem] = source.count <= 6000 ? source : stride(
            from: 0, to: source.count,
            by: max(1, source.count / 6000)).map { source[$0] }
        let rows: [[Any]] = capped.map { [$0.time, $0.text, Int($0.color), $0.mode] }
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

    /// year/typeName/episodeIndex/episodeCount 供五平台对集区分同名不同年、
    /// 电影与剧集、综艺期数（集名解析不出集号时用集序号兜底）
    func loadDanmaku(sources: [MediaSource], title: String, episode: String,
                     year: String = "", typeName: String = "",
                     episodeIndex: Int = 0, episodeCount: Int = 0) {
        danmakuItems = []
        pushDanmakuItems() // 切集先清掉网页层上一集弹幕
        danmakuStatus = "弹幕加载中…"
        danmakuGeneration += 1
        let generation = danmakuGeneration
        Task {
            // 五大平台弹幕优先，无结果再走用户添加的弹幕源
            // generation 校验：切集后上一集的慢请求回来不能覆盖当前集弹幕
            let platformItems = await PlatformDanmakuService.fetch(
                title: title, episode: episode, year: year, typeName: typeName,
                episodeIndex: episodeIndex, episodeCount: episodeCount)
            // 平台弹幕太少（错集/短片/兜底源）时不直接用，继续比用户源和兜底源取多的
            var bestItems = platformItems
            if platformItems.count >= 300 {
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
                if items.count > bestItems.count { bestItems = items }
                if bestItems.count >= 300 { break }
            }
            // 最后兜底：内置弹弹play兼容源（实测通），平台和用户源都无结果时用
            if bestItems.count < 300 {
                let fallback = await DanmakuService.fetch(
                    base: "https://danmaku-api.152468.xyz", title: title, episode: episode)
                if fallback.count > bestItems.count { bestItems = fallback }
            }
            if !bestItems.isEmpty {
                let items = bestItems
                await MainActor.run {
                    guard generation == self.danmakuGeneration else { return }
                    self.danmakuItems = items
                    self.pushDanmakuItems()
                    self.danmakuStatus = "弹幕 \(items.count) 条"
                }
                return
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


/// 播放页禁用系统边缘滑动返回：横滑快进从左边缘起手会被识别成返回，
/// 播放中突然跳回首页。返回只走播放器左上角返回键。
struct DisableInteractivePop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {
        DispatchQueue.main.async {
            vc.navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        }
    }
    static func dismantleUIViewController(_ vc: UIViewController, coordinator: ()) {
        vc.navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }
}

struct PlayerSurface: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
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
    var danmakuYear: String = ""
    var danmakuTypeName: String = ""
    var danmakuEpisodeIndex: Int = 0
    var danmakuEpisodeCount: Int = 0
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
                // 一起看/投屏小胶囊：手机 12pt 紧凑，不挤标题；液态玻璃
                let compact = sizeClass != .regular
                HStack(spacing: compact ? 6 : 8) {
                    Spacer()
                    if watchManager != nil {
                        Button { showWatchTogether = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "person.2.fill")
                                    .font(.system(size: compact ? 11 : 13))
                                Text("一起看")
                            }
                            .font(.system(size: compact ? 12 : 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.95))
                            .padding(.horizontal, compact ? 9 : 11)
                            .padding(.vertical, compact ? 6 : 7)
                            .liquidGlass(cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("一起看")
                    }
                    ZStack(alignment: .trailing) {
                        RoutePicker(tint: .clear)
                            .frame(width: compact ? 56 : 64, height: compact ? 30 : 34)
                        HStack(spacing: 4) {
                            Image(systemName: "airplayvideo")
                                .font(.system(size: compact ? 11 : 13))
                            Text("投屏")
                        }
                        .font(.system(size: compact ? 12 : 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.95))
                        .padding(.horizontal, compact ? 9 : 11)
                        .padding(.vertical, compact ? 6 : 7)
                        .liquidGlass(cornerRadius: 16)
                        .allowsHitTesting(false)
                    }
                }
                Spacer()
            }
            .padding(.top, 6).padding(.trailing, 10)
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
            // 手动改了片名就不再带原片的年份/类型打分，避免纠正被旧元数据否掉
            let sameTitle = name == danmakuTitle
            controller.loadDanmaku(sources: [], title: name, episode: danmakuEpisode,
                                   year: sameTitle ? danmakuYear : "",
                                   typeName: sameTitle ? danmakuTypeName : "",
                                   episodeIndex: danmakuEpisodeIndex,
                                   episodeCount: danmakuEpisodeCount)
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
    /// 手动重匹配的弹幕片名：切集后继续用它对集，不能每集退回原片名
    @State private var danmakuTitleOverride: String? = nil
    @State private var resolutionLabels: [String: String] = [:]
    @State private var related: [VodItem] = []
    @State private var expandedIntro = false
    @State private var episodePage = 0
    @State private var fullscreen = false
    @State private var started = false
    /// 已退出播放页：setup/自动换源等异步任务回来时不能再起播（返回后后台有声音）
    @State private var exited = false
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
    /// 网格/抽屉共用的高亮序号（当前线路内）：与标题同一数据源（实际在播集）。
    /// 跨线路时按集名定位（期数/日期/上中下都算），定位不到返回 nil 不高亮，
    /// 不能退回 episodeIndex 高亮另一集；上/下集也不能同时高亮两格。
    private var highlightedEpisodeIndex: Int? {
        guard let group = currentGroup else { return nil }
        if playingEpisodeName.isEmpty {
            return group.episodes.indices.contains(episodeIndex) ? episodeIndex : nil
        }
        if groupIndex == playingGroupIndex,
           group.episodes.indices.contains(playingEpisodeIndex) {
            return playingEpisodeIndex
        }
        return locateEpisodeIndex(in: group, name: playingEpisodeName)
    }
    private func isPlayingEpisode(index: Int) -> Bool {
        index == highlightedEpisodeIndex
    }
    /// 弹幕对集用的片名（手动重匹配优先）
    private var danmakuQueryTitle: String { danmakuTitleOverride ?? shown.name }
    /// 弹幕对集用的集序号/总集数以实际在播线路为准（不是当前浏览线路的位置）
    private var danmakuEpisodePosition: Int {
        (playingEpisodeName.isEmpty ? episodeIndex : playingEpisodeIndex) + 1
    }
    private var danmakuEpisodeTotal: Int {
        if !playingEpisodeName.isEmpty, groups.indices.contains(playingGroupIndex) {
            return groups[playingGroupIndex].episodes.count
        }
        return currentGroup?.episodes.count ?? 0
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
        .background(DisableInteractivePop().frame(width: 0, height: 0))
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
            // 全屏/选源弹窗呈现也会触发 onDisappear，那不是退出，不能停播/置 exited
            guard !fullscreen, !showSourcePicker else { return }
            exited = true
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
            title: shown.name,
            lineNames: groups.map { $0.name },
            resolutionLabels: resolutionLabels,
            speedLabels: speedLabels,
            selectedLine: groupIndex,
            onSelectLine: { index in selectGroup(index) },
            onBack: {
                if isFullscreen { fullscreen = false }
                else { exited = true; controller.stop(); presentationMode.wrappedValue.dismiss() }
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
            currentEpisodeIndex: highlightedEpisodeIndex ?? -1,
            onSelectEpisode: { index in selectEpisode(index) },
            danmakuTitle: danmakuQueryTitle,
            danmakuEpisode: playingName,
            danmakuYear: shown.year,
            danmakuTypeName: shown.typeName,
            danmakuEpisodeIndex: danmakuEpisodePosition,
            danmakuEpisodeCount: danmakuEpisodeTotal,
            onRematchDanmaku: { name in
                danmakuTitleOverride = name == shown.name ? nil : name
                controller.loadDanmaku(
                    sources: store.danmakuSources, title: name, episode: playingName,
                    year: danmakuTitleOverride == nil ? shown.year : "",
                    typeName: danmakuTitleOverride == nil ? shown.typeName : "",
                    episodeIndex: danmakuEpisodePosition,
                    episodeCount: danmakuEpisodeTotal)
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
        let t = seconds.isFinite ? max(0, Int(seconds)) : 0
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
                            .font(isPlayingEpisode(index: index)
                                  ? .subheadline.bold() : .subheadline)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .foregroundColor(Theme.text)
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .background(isPlayingEpisode(index: index)
                                        ? Theme.accent.opacity(0.45) : Color.clear)
                            .liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func episodeShortName(_ name: String, index: Int) -> String {
        // 与弹幕对集同一套集名解析：日期显示月-日，集号保留上/中/下，
        // 不能把集名里所有数字拼起来（2024-01-05 会变成 20240105，
        // 第12集上/下会变成两个一样的 12）
        let label = PlatformDanmakuService.episodeLabel(name)
        if let date = label.date, date.count == 8 {
            let md = "\(date.dropFirst(4).prefix(2))-\(date.suffix(2))"
            return md + (label.part ?? "")
        }
        if let number = label.number ?? label.issue {
            return "\(number)\(label.part ?? "")"
        }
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


    /// 同一集判定与弹幕对集共用 PlatformDanmakuService.episodeLabel：
    /// 第03集=第3集=EP3=第三集，第2期上≠第2期下≠第2期，日期按日期对，
    /// 加更/花絮等版别不同不算同一集。以前只拼数字，上下集会串集、
    /// 中文数字集名对不上、日期集名拼成八位数。
    private static func sameEpisode(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let la = PlatformDanmakuService.episodeLabel(a)
        let lb = PlatformDanmakuService.episodeLabel(b)
        if la.part != lb.part || la.edition != lb.edition { return false }
        if let da = la.date, let db = lb.date { return da == db }
        if la.date != nil || lb.date != nil { return false }
        guard let na = la.number ?? la.issue, let nb = lb.number ?? lb.issue
        else { return false }
        return na == nb
    }

    /// 每集自己的续播进度（片名+集标识），换集不能串上一集的进度
    private static func episodeProgressKey(title: String, episode: String) -> String {
        let label = PlatformDanmakuService.episodeLabel(episode)
        let identity: String
        if let date = label.date {
            identity = "d" + date
        } else if let number = label.number ?? label.issue {
            identity = "n\(number)"
        } else {
            identity = "t" + episode.lowercased().filter { !$0.isWhitespace }
        }
        return HistoryStore.titleKey(title) + "|" + identity
            + "|" + (label.part ?? "") + "|" + (label.edition ?? "")
    }

    private static func savedEpisodeProgress(title: String, episode: String) -> Double? {
        let all = UserDefaults.standard.dictionary(forKey: "cattv.episodeProgress.v1")
            as? [String: Double] ?? [:]
        return all[episodeProgressKey(title: title, episode: episode)]
    }

    private static func saveEpisodeProgress(title: String, episode: String,
                                            position: Double, duration: Double) {
        guard position > 0 else { return }
        var all = UserDefaults.standard.dictionary(forKey: "cattv.episodeProgress.v1")
            as? [String: Double] ?? [:]
        let key = episodeProgressKey(title: title, episode: episode)
        // 看完（距结尾10秒内）清掉，下次从头
        if duration > 0 && position >= duration - 10 {
            all.removeValue(forKey: key)
        } else {
            all[key] = position
        }
        if all.count > 500 { all = Dictionary(uniqueKeysWithValues: Array(all.prefix(500))) }
        UserDefaults.standard.set(all, forKey: "cattv.episodeProgress.v1")
    }

    /// 只对集号/日期（忽略上中下）：对方线路没拆上下集时定位整集用
    private static func sameEpisodeNumber(_ a: String, _ b: String) -> Bool {
        let la = PlatformDanmakuService.episodeLabel(a)
        let lb = PlatformDanmakuService.episodeLabel(b)
        if let da = la.date, let db = lb.date { return da == db }
        if la.date != nil || lb.date != nil { return false }
        guard let na = la.number ?? la.issue, let nb = lb.number ?? lb.issue
        else { return false }
        return na == nb
    }

    /// 在某条线路里定位同一集：精确同集优先；其次对方未拆上下集时的
    /// 唯一整集；都定位不到返回 nil（高亮用），不猜。
    private func locateEpisodeIndex(in group: PlayGroup, name: String) -> Int? {
        if name.isEmpty { return nil }
        if let index = group.episodes.firstIndex(where: { Self.sameEpisode($0.name, name) }) {
            return index
        }
        let wanted = PlatformDanmakuService.episodeLabel(name)
        guard wanted.edition == nil else { return nil }
        let whole = group.episodes.indices.filter { index in
            let label = PlatformDanmakuService.episodeLabel(group.episodes[index].name)
            return label.part == nil && label.edition == nil
                && Self.sameEpisodeNumber(group.episodes[index].name, name)
        }
        return whole.count == 1 ? whole[0] : nil
    }

    /// 切线路/换源定位同一集：定位不到才退回同序号（夹紧）
    private func locateEpisode(in group: PlayGroup, name: String, fallbackIndex: Int) -> Int {
        if let index = locateEpisodeIndex(in: group, name: name) { return index }
        return min(max(0, fallbackIndex), max(0, group.episodes.count - 1))
    }

    private func setup() async {
        if groups.isEmpty, let source = effectiveSource {
            detail = try? await CMSService.fetchDetail(base: source.url, id: item.id)
        }
        guard !exited else { return }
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
            for (gi, group) in groups.enumerated() {
                if let ei = locateEpisodeIndex(in: group, name: initialEpisodeName) {
                    groupIndex = gi; episodeIndex = ei; episodePage = ei / 20
                    break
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
        for (gi, group) in groups.enumerated() {
            if let ei = locateEpisodeIndex(in: group, name: episodeName) {
                locatedGroup = gi; locatedEpisode = ei
                break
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
            if let ei = locateEpisodeIndex(in: g, name: episodeName) {
                return g.episodes[ei].url
            }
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
        guard !autoSwitching, !exited else { return }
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
        guard !exited, let group = currentGroup, let ep = currentEpisode else { return }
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
        if resume && resumeAtOverride == nil {
            // 续播只对同一集：先查这一集自己的进度；
            // 历史记录只有集名对得上才用，上一集的进度绝不带到下一集
            if let saved = Self.savedEpisodeProgress(title: shown.name, episode: ep.name),
               saved > 5 {
                resumeAt = saved
            } else if let record = history.records.first(where: {
                $0.name == shown.name && Self.sameEpisode($0.episodeName, ep.name)
            }), record.position > 5,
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
        let progressTitle = shown.name
        let progressEpisode = ep.name
        controller.onProgress = { [weak history] position, duration in
            history?.updateProgress(id: recordID, position: position, duration: duration)
            Self.saveEpisodeProgress(title: progressTitle, episode: progressEpisode,
                                     position: position, duration: duration)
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
            guard autoNext, groups.indices.contains(playingGroupIndex),
                  playingEpisodeIndex + 1 < groups[playingGroupIndex].episodes.count
            else { return }
            toolMessage = "自动播放下一集"
            // 下一集以实际在播线路为准，groupIndex 与在播线路脱节时先对齐
            groupIndex = playingGroupIndex
            selectEpisode(playingEpisodeIndex + 1, forceStart: true)
        }
        playingEpisodeName = ep.name
        controller.title = shown.name
        controller.load(urlString: ep.url, resumeAt: resumeAt)
        let activity = NSUserActivity(activityType: "app.cattv.ios.continueWatching")
        activity.title = "继续看 \(shown.name)"
        activity.isEligibleForSearch = true
        activity.isEligibleForPrediction = true
        activity.becomeCurrent()
        controller.updateNowPlaying(title: "\(shown.name) \(ep.name)")
        // 弹幕对集与标题/高亮同一集：片名（手动重匹配优先）+年份/类型+集名+集序号
        controller.loadDanmaku(
            sources: store.danmakuSources, title: danmakuQueryTitle, episode: ep.name,
            year: danmakuTitleOverride == nil ? shown.year : "",
            typeName: danmakuTitleOverride == nil ? shown.typeName : "",
            episodeIndex: actualIndex + 1, episodeCount: group.episodes.count)
        controller.onDanmakuToggle = { [self] on in
            if on && controller.danmakuItems.isEmpty {
                // 读当前重匹配片名，不能用起播时捕获的旧片名覆盖手动纠正
                controller.loadDanmaku(
                    sources: store.danmakuSources, title: danmakuQueryTitle,
                    episode: playingName,
                    year: danmakuTitleOverride == nil ? shown.year : "",
                    typeName: danmakuTitleOverride == nil ? shown.typeName : "",
                    episodeIndex: danmakuEpisodePosition,
                    episodeCount: danmakuEpisodeTotal)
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
        guard !playingName.isEmpty else { return }
        let recordID = "title|" + HistoryStore.titleKey(shown.name)
        if controller.current > 0 {
            history.updateProgress(id: recordID, position: controller.current, duration: controller.duration)
            Self.saveEpisodeProgress(title: shown.name, episode: playingName,
                                     position: controller.current, duration: controller.duration)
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
        // 同一集换线路：续这一集自己的进度
        playCurrent(resume: true)
    }

    private func selectEpisode(_ index: Int, forceStart: Bool = false) {
        guard let group = currentGroup, group.episodes.indices.contains(index),
              !isPlayingEpisode(index: index) || episodeIndex != index else { return }
        saveProgress()
        episodeIndex = index
        episodePage = index / 20
        // 手动换集：只续这一集自己的进度，没有就从头；
        // 自动下一集 forceStart 永远从头
        playCurrent(resume: !forceStart)
    }

    /// 一起看：观众跟随房主切到同一集（集名/集数定位，跨线路找）
    private func syncEpisode(named name: String) {
        guard !exited else { return }
        for (gi, group) in groups.enumerated() {
            if let ei = locateEpisodeIndex(in: group, name: name) {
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
    @State private var exited = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !fullscreen {
                PlayerSurface(
                    controller: controller, title: title,
                    onBack: { exited = true; controller.stop(); presentationMode.wrappedValue.dismiss() },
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
            guard !exited else { return }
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
            exited = true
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
/* 播放器样式移植自 PandaTv（MIT License）：styles/tokens.css 设计令牌 +
   styles/player.css + styles/mobile.css 移动端播放器 + styles/controls.css 按钮。
   类名保留他的 player__/seek__/osd 命名；安全区用 env() 对应他的 --sat/--sar/--sab/--sal。 */
*{margin:0;padding:0;box-sizing:border-box;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}
:root{
  --ink-950:#0e0d0b;--ink-900:#151412;--ink-850:#1d1c19;--ink-800:#262421;
  --paper-100:#efeae2;--paper-50:#fcfaf6;--bamboo-400:#79d4a1;
  --ink-rgb:14 13 11;--paper-rgb:239 234 226;--bamboo-rgb:121 212 161;
  --c-surface:var(--ink-900);--c-raised:var(--ink-850);--c-raised-2:var(--ink-800);
  --c-fill:rgb(var(--paper-rgb)/.07);--c-fill-2:rgb(var(--paper-rgb)/.12);--c-fill-3:rgb(var(--paper-rgb)/.2);
  --c-line:rgb(var(--paper-rgb)/.08);--c-line-2:rgb(var(--paper-rgb)/.16);
  --c-text:var(--paper-100);--c-text-2:rgb(var(--paper-rgb)/.7);--c-text-3:rgb(var(--paper-rgb)/.52);
  --accent:var(--bamboo-400);--c-accent:var(--accent);
  --c-glass-strong:rgb(20 19 17/.9);--c-media-dim:rgb(var(--ink-rgb)/.42);
  --blur-glass:blur(24px) saturate(1.5);--blur-soft:blur(12px) saturate(1.3);
  --sp-1:4px;--sp-2:8px;--sp-3:12px;--sp-4:16px;--sp-6:24px;
  --r-sm:8px;--r-md:12px;--r-lg:16px;--r-full:999px;
  --sh-1:0 1px 2px rgb(0 0 0/.32);--sh-2:0 10px 28px -10px rgb(0 0 0/.56);
  --sh-3:0 18px 50px -14px rgb(0 0 0/.66),0 0 0 1px var(--c-line);
  --dur-1:120ms;--dur-2:200ms;--dur-3:320ms;--ease-out:cubic-bezier(.22,1,.36,1);
  --control-md:38px;--control-lg:46px;
  --sat:env(safe-area-inset-top,0px);--sar:env(safe-area-inset-right,0px);
  --sab:env(safe-area-inset-bottom,0px);--sal:env(safe-area-inset-left,0px);
}
html,body{width:100%;height:100%;background:#000;overflow:hidden;
  font-family:"Inter Variable","Noto Sans SC Variable","PingFang SC","Microsoft YaHei UI",system-ui,sans-serif;color:var(--c-text)}
#wrap{position:relative;width:100%;height:100%;overflow:hidden;overflow:clip;background:#000}
video{width:100%;height:100%;object-fit:contain;background:#000;display:block;touch-action:none;-webkit-touch-callout:none}
video::-webkit-media-controls{display:none!important}
video::-webkit-media-controls-enclosure{display:none!important}
.icon{flex:none;width:var(--icon,20px);height:var(--icon,20px);fill:none;stroke:currentColor;
  stroke-width:1.75;stroke-linecap:round;stroke-linejoin:round;pointer-events:none}
#danmakuCanvas{position:absolute;inset:0;width:100%;height:100%;z-index:3;pointer-events:none;
  transition:opacity var(--dur-2) var(--ease-out)}
#wrap[data-gesturing] #danmakuCanvas{opacity:.28}
/* 上下两道压暗（他的 .player__shade） */
.player__shade{position:absolute;inset:0;z-index:2;pointer-events:none;
  background:linear-gradient(to bottom,rgb(0 0 0/.62) 0%,rgb(0 0 0/.24) 12%,rgb(0 0 0/0) 26%),
             linear-gradient(to top,rgb(0 0 0/.78) 0%,rgb(0 0 0/.44) 14%,rgb(0 0 0/0) 34%);
  transition:opacity var(--dur-3) var(--ease-out)}
/* 按钮（他的 controls.css） */
.btn{display:inline-flex;flex:none;gap:var(--sp-2);align-items:center;justify-content:center;
  height:var(--control-md);padding-inline:18px;font-size:14px;font-weight:500;line-height:1;
  color:var(--c-text);white-space:nowrap;background:var(--c-fill-2);border-radius:var(--r-full);
  cursor:pointer;transition:background var(--dur-1),color var(--dur-1),scale var(--dur-1) var(--ease-out),opacity var(--dur-1)}
.btn:active{scale:.97}
.btn--ghost{color:var(--c-text-2);background:transparent}
.btn--ghost:active{background:var(--c-fill)}
.icon-btn{display:inline-grid;flex:none;place-items:center;width:var(--control-md);height:var(--control-md);
  color:var(--c-text-2);border-radius:var(--r-full);cursor:pointer;
  transition:background var(--dur-1),color var(--dur-1),scale var(--dur-1) var(--ease-out)}
.icon-btn:active{background:var(--c-fill-2);scale:.92}
.icon-btn--lg{width:var(--control-lg);height:var(--control-lg);color:var(--c-text)}
/* 顶栏（他的 .player__top 移动端） */
#top{position:absolute;inset:0 0 auto;z-index:5;display:flex;gap:var(--sp-3);align-items:center;
  height:calc(56px + var(--sat));padding-top:var(--sat);
  padding-right:148px;padding-left:max(var(--sp-3),var(--sal));
  transition:opacity var(--dur-3) var(--ease-out),translate var(--dur-3) var(--ease-out)}
.player__heading{display:flex;gap:var(--sp-3);align-items:baseline;min-width:0}
#title{overflow:hidden;font-size:16px;font-weight:600;line-height:1.4;text-overflow:ellipsis;white-space:nowrap}
#ep{display:none;flex:none;max-width:60%;overflow:hidden;font-size:14px;line-height:1.4;color:var(--c-text-2);
  text-overflow:ellipsis;white-space:nowrap}
#cast{display:none}
/* 中央大播放键 / 缓冲圈（他的 .player__center/.player__bigplay/.spinner） */
.player__center{position:absolute;inset:0;z-index:4;display:grid;place-items:center;pointer-events:none}
.player__center>*{grid-area:1/1}
#bigplay{display:grid;place-items:center;width:76px;height:76px;color:var(--c-text);pointer-events:auto;
  background:rgb(var(--ink-rgb)/.5);border-radius:var(--r-full);box-shadow:inset 0 0 0 1px var(--c-line-2);
  opacity:0;scale:.86;-webkit-backdrop-filter:var(--blur-soft);backdrop-filter:var(--blur-soft);
  transition:opacity var(--dur-2) var(--ease-out),scale var(--dur-2) var(--ease-out),background var(--dur-1)}
#bigplay .icon{--icon:32px;translate:2px 0}
#wrap[data-paused] #bigplay{opacity:1;scale:1}
#wrap:not([data-paused]) #bigplay{pointer-events:none}
#wrap[data-waiting] #bigplay{opacity:0}
#spinner{width:44px;height:44px;opacity:0;transition:opacity var(--dur-2);
  border:3px solid rgb(var(--paper-rgb)/.18);border-top-color:var(--c-text);
  border-radius:var(--r-full);animation:spin 800ms linear infinite;display:none}
#wrap[data-waiting] #spinner{opacity:1}
@keyframes spin{to{transform:rotate(360deg)}}
@media (max-width:640px){
  #bigplay{width:52px;height:52px;background:rgb(var(--ink-rgb)/.42);
    box-shadow:0 6px 18px rgb(0 0 0/.26),inset 0 0 0 1px rgb(var(--paper-rgb)/.14);
    -webkit-backdrop-filter:blur(10px);backdrop-filter:blur(10px)}
  #bigplay .icon{--icon:22px;translate:1px 0}
}
/* 瞬时反馈 OSD（他的 .osd） */
.osd{position:absolute;top:calc(56px + var(--sat) + var(--sp-4));left:50%;z-index:7;
  display:flex;gap:var(--sp-2);align-items:center;height:40px;padding-inline:var(--sp-4);
  font-size:14px;font-weight:500;font-variant-numeric:tabular-nums;line-height:1;pointer-events:none;
  background:var(--c-glass-strong);border-radius:var(--r-full);opacity:0;translate:-50% -6px;
  -webkit-backdrop-filter:var(--blur-glass);backdrop-filter:var(--blur-glass);
  transition:opacity var(--dur-2) var(--ease-out),translate var(--dur-2) var(--ease-out)}
.osd[data-open]{opacity:1;translate:-50% 0}
/* 手势提示（他的 .player__gesture 移动端） */
.player__gesture{position:absolute;inset:0;z-index:7;display:none;gap:8px;align-items:center;
  justify-content:center;width:max-content;max-width:90%;height:42px;padding-inline:18px;margin:auto;
  font-size:14px;font-weight:500;font-variant-numeric:tabular-nums;color:var(--paper-50);
  pointer-events:none;background:rgb(var(--ink-rgb)/.86);border-radius:var(--r-full);box-shadow:var(--sh-2)}
.player__gesture .icon{color:var(--c-accent)}
.player__gesture time+span{font-size:12px;color:var(--c-text-2)}
.player__gesture[data-speed]{top:calc(60px + var(--sat));bottom:auto;height:36px}
/* 底部控制区（他的 .player__bottom/.player__bar 移动端） */
#bottom{position:absolute;inset:auto 0 0;z-index:5;
  padding:0 max(var(--sp-3),var(--sar)) max(var(--sp-3),var(--sab)) max(var(--sp-3),var(--sal));
  transition:opacity var(--dur-3) var(--ease-out),translate var(--dur-3) var(--ease-out)}
#row{display:flex;align-items:center;justify-content:space-between;height:52px;margin-top:var(--sp-1)}
.player__group{display:flex;gap:var(--sp-1);align-items:center;min-width:0}
#row .icon-btn{width:44px;height:44px;color:var(--c-text)}
#row .btn--ghost{color:var(--c-text)}
#play .icon{--icon:28px}
#time{margin-left:var(--sp-3);font-size:13px;font-variant-numeric:tabular-nums;line-height:1;
  color:var(--c-text);white-space:nowrap}
#time span{color:var(--c-text-3)}
#danmaku .icon{--icon:20px}
#danmaku[data-on]{color:var(--c-accent)}
#full{flex:none;order:2}
/* 进度条（他的 .seek 移动端：大触摸区、滑块常显、缓冲段、时间气泡） */
.seek{position:relative;height:32px;margin-inline:var(--sp-2);cursor:pointer;touch-action:none}
.seek__track{position:absolute;inset:14px 0 auto;height:4px;overflow:hidden;
  background:rgb(var(--paper-rgb)/.2);border-radius:var(--r-full);
  transition:scale var(--dur-1) var(--ease-out)}
.seek[data-dragging] .seek__track{scale:1 1.5}
.seek__buffer,.seek__played{position:absolute;inset:0 auto 0 0}
.seek__buffer{background:rgb(var(--paper-rgb)/.26)}
.seek__played{width:100%;background:var(--c-accent);transform-origin:left center;will-change:transform}
.seek__cursor{position:absolute;top:0;right:100%;width:100%;pointer-events:none;will-change:transform}
.seek__thumb{position:absolute;top:9px;left:100%;width:14px;height:14px;background:var(--paper-50);
  border-radius:var(--r-full);box-shadow:var(--sh-1);translate:-50% 0}
.seek__tip{position:absolute;bottom:36px;left:clamp(24px,var(--h,0%),calc(100% - 24px));
  display:grid;place-items:center;height:26px;padding-inline:var(--sp-2);font-size:12px;
  font-variant-numeric:tabular-nums;line-height:1;pointer-events:none;background:var(--c-raised-2);
  border-radius:var(--r-sm);box-shadow:var(--sh-2);opacity:0;translate:-50% 0;
  transition:opacity var(--dur-1)}
.seek[data-dragging] .seek__tip{opacity:1}
/* 菜单（他的 overlays.css .menu：倍速/画面） */
.menu{position:absolute;z-index:9;min-width:168px;max-height:min(360px,calc(100% - 116px));
  padding:6px;overflow:hidden auto;background:var(--c-raised);border-radius:var(--r-lg);
  box-shadow:var(--sh-3);display:none;scrollbar-width:none}
.menu__item{display:flex;gap:var(--sp-3);align-items:center;height:36px;padding:0 10px 0 12px;
  font-size:14px;line-height:1;color:var(--c-text-2);white-space:nowrap;cursor:pointer;border-radius:var(--r-sm)}
.menu__item:active{color:var(--c-text);background:var(--c-fill)}
.menu__item[data-checked]{font-weight:500;color:var(--c-text)}
.menu__check{display:grid;place-items:center;margin-left:auto;color:var(--c-accent)}
.menu__check .icon{--icon:16px}
#speedMenu{right:120px;bottom:calc(96px + var(--sab))}
#pictureMenu{right:max(var(--sp-3),var(--sar));bottom:calc(96px + var(--sab))}
.pmTitle{display:none}
/* 锁屏（他的 .player__lock/.player__unlock/.player__lock-shield 移动端） */
#lockBtn,#unlock{position:absolute;top:50%;left:max(var(--sp-4),var(--sal));z-index:6;
  display:grid;place-items:center;width:48px;height:48px;color:var(--paper-50);cursor:pointer;
  touch-action:none;filter:drop-shadow(0 1px 2px rgb(0 0 0/.7));transform:translateY(-50%)}
#lockBtn .icon,#unlock .icon{--icon:26px}
#unlock{z-index:8;display:none}
#lockShield{position:absolute;inset:0;z-index:6;display:none;width:100%;height:100%;
  touch-action:none;background:transparent;-webkit-touch-callout:none}
/* 静止淡出（他的 [data-idle]） */
#wrap[data-idle] #top{pointer-events:none;opacity:0;translate:0 -8px}
#wrap[data-idle] #bottom{pointer-events:none;opacity:0;translate:0 8px}
#wrap[data-idle] .player__shade{opacity:0}
#wrap[data-idle] #lockBtn{pointer-events:none;opacity:0}
#lockBtn{transition:opacity var(--dur-3) var(--ease-out)}
#wrap[data-locked] #top,#wrap[data-locked] #bottom,#wrap[data-locked] .player__shade{visibility:hidden;transition:none}
#wrap[data-locked] #bigplay,#wrap[data-locked] .osd,#wrap[data-locked] #lockBtn{display:none}
/* 手机窄屏：按钮收紧，底栏可横滑（他的 phone 嵌入式尺寸） */
@media (max-width:640px){
  #top{height:calc(46px + var(--sat));padding-right:142px;gap:6px}
  #top .icon-btn--lg{width:36px;height:36px}
  #top .icon-btn--lg .icon{--icon:19px}
  #title{font-size:13px}
  #bottom{padding-inline:8px}
  .seek{height:26px;margin-inline:4px}
  .seek__track{inset:11px 0 auto}
  .seek__thumb{top:6px;width:12px;height:12px}
  #row{height:42px;overflow:hidden}
  #row .icon-btn{width:34px;height:34px}
  #play .icon{--icon:23px}
  #row .btn--ghost{height:34px;padding-inline:7px;font-size:12px;gap:0}
  #danmaku .icon{display:none}
  #time{margin-left:3px;font-size:11px}
  #lockBtn,#unlock{width:40px;height:40px;left:8px}
  #lockBtn .icon,#unlock .icon{--icon:21px}
  .menu{min-width:140px}
}
</style>
</head><body>
<div id="wrap">
<video id="v" playsinline webkit-playsinline x-webkit-airplay="allow" preload="auto"></video>
<div class="player__shade"></div>
<header id="top">
  <div class="icon-btn icon-btn--lg" id="back" role="button" aria-label="返回"><svg class="icon" viewBox="0 0 24 24"><path d="m12 19-7-7 7-7"/><path d="M19 12H5"/></svg></div>
  <div class="player__heading"><span id="title"></span><span id="ep"></span></div>
  <div class="btn" id="cast">投屏</div>
</header>
<div class="player__center">
  <div id="bigplay" role="button" aria-label="播放"><svg class="icon" viewBox="0 0 24 24"><path fill="currentColor" stroke="none" d="M7.5 5.13v13.74a1.1 1.1 0 0 0 1.67.94l11.3-6.87a1.1 1.1 0 0 0 0-1.88L9.17 4.19a1.1 1.1 0 0 0-1.67.94Z"/></svg></div>
  <span id="spinner" role="status" aria-label="加载中"></span>
</div>
<div class="osd" id="osd" role="status"></div>
<div class="player__gesture" id="gesturePill" role="status"></div>
<div id="lockShield"></div>
<div id="lockBtn" role="button" aria-label="锁屏"><svg class="icon" viewBox="0 0 24 24"><rect x="4" y="10" width="16" height="11.5" rx="3"/><path d="M7.5 10V7a4.5 4.5 0 0 1 8.84-1.2M12 14.5V17"/></svg></div>
<div id="unlock" role="button" aria-label="解锁"><svg class="icon" viewBox="0 0 24 24"><rect x="4" y="10" width="16" height="11.5" rx="3"/><path d="M7.5 10V7a4.5 4.5 0 0 1 9 0v3M12 14.5V17"/></svg></div>
<div id="bottom">
  <div class="seek" id="progress" role="slider" aria-label="进度">
    <div class="seek__track" id="seekTrack"><i class="seek__played" id="seekPlayed"></i></div>
    <span class="seek__cursor" id="seekCursor"><i class="seek__thumb"></i></span>
    <span class="seek__tip" id="seekTip">00:00</span>
  </div>
  <div id="row">
    <div class="player__group">
      <div class="icon-btn" id="play" role="button" aria-label="播放/暂停"></div>
      <div id="time"><time id="timeCur">00:00</time><span> / <time id="timeDur">00:00</time></span></div>
    </div>
    <div class="player__group">
      <div class="btn btn--ghost" id="danmaku" role="button" aria-label="弹幕设置"><svg class="icon" viewBox="0 0 24 24"><rect width="18" height="14" x="3" y="5" rx="2" ry="2"/><path d="M7 15h4M15 15h2M7 11h2M13 11h4"/></svg><span>弹幕</span></div>
      <div class="btn btn--ghost" id="episodes">选集</div>
      <div class="btn btn--ghost" id="speed">倍速</div>
      <div class="btn btn--ghost" id="picture">画面</div>
      <div class="btn btn--ghost" id="lines">线路</div>
      <div class="icon-btn" id="pip" role="button" aria-label="小窗"><svg class="icon" viewBox="0 0 24 24"><path d="M21 9V6a2 2 0 0 0-2-2H4a2 2 0 0 0-2 2v10c0 1.1.9 2 2 2h4"/><rect width="10" height="7" x="12" y="13" rx="2"/></svg></div>
      <div class="icon-btn" id="full" role="button" aria-label="全屏"><svg class="icon" viewBox="0 0 24 24"><path d="M8 3H5a2 2 0 0 0-2 2v3"/><path d="M21 8V5a2 2 0 0 0-2-2h-3"/><path d="M3 16v3a2 2 0 0 0 2 2h3"/><path d="M16 21h3a2 2 0 0 0 2-2v-3"/></svg></div>
    </div>
  </div>
</div>
<div class="menu" id="speedMenu"></div>
<div class="menu" id="pictureMenu">
<div class="menu__item pmItem" data-mode="contain">适应<span class="menu__check pmCheck"></span></div>
<div class="menu__item pmItem" data-mode="cover">填充<span class="menu__check pmCheck"></span></div>
<div class="menu__item pmItem" data-mode="fill">拉伸<span class="menu__check pmCheck"></span></div></div>
</div>
<script>
var v=document.getElementById('v'),wrap=document.getElementById('wrap');
var topBar=document.getElementById('top'),bottomBar=document.getElementById('bottom');
var playBtn=document.getElementById('play'),timeEl=document.getElementById('time');
var progress=document.getElementById('progress'),spinner=document.getElementById('spinner');
var titleEl=document.getElementById('title'),speedBtn=document.getElementById('speed');
var danmakuBtn=document.getElementById('danmaku'),speedMenu=document.getElementById('speedMenu');
var osdEl=document.getElementById('osd'),osdTimer=null;
var epEl=document.getElementById('ep');
var ICONS={
  play:'<svg class="icon" viewBox="0 0 24 24"><path fill="currentColor" stroke="none" d="M7.5 5.13v13.74a1.1 1.1 0 0 0 1.67.94l11.3-6.87a1.1 1.1 0 0 0 0-1.88L9.17 4.19a1.1 1.1 0 0 0-1.67.94Z"/></svg>',
  pause:'<svg class="icon" viewBox="0 0 24 24"><rect fill="currentColor" stroke="none" x="5.75" y="4.25" width="4.5" height="15.5" rx="1.3"/><rect fill="currentColor" stroke="none" x="13.75" y="4.25" width="4.5" height="15.5" rx="1.3"/></svg>',
  forward:'<svg class="icon" viewBox="0 0 24 24"><path d="M12 6a2 2 0 0 1 3.414-1.414l6 6a2 2 0 0 1 0 2.828l-6 6A2 2 0 0 1 12 18z"/><path d="M2 6a2 2 0 0 1 3.414-1.414l6 6a2 2 0 0 1 0 2.828l-6 6A2 2 0 0 1 2 18z"/></svg>',
  rewind:'<svg class="icon" viewBox="0 0 24 24"><path d="M12 6a2 2 0 0 0-3.414-1.414l-6 6a2 2 0 0 0 0 2.828l6 6A2 2 0 0 0 12 18z"/><path d="M22 6a2 2 0 0 0-3.414-1.414l-6 6a2 2 0 0 0 0 2.828l6 6A2 2 0 0 0 22 18z"/></svg>',
  check:'<svg class="icon" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>'
};
// OSD 瞬时反馈（PandaTv .osd，OSD_MS=900）
function showOsd(icon,text){
  osdEl.innerHTML=ICONS[icon]+'<span>'+text+'</span>';
  osdEl.setAttribute('data-open','');
  clearTimeout(osdTimer);
  osdTimer=setTimeout(function(){osdEl.removeAttribute('data-open');},900);
}
function setTitleText(t){
  // 播放器顶栏只显示片名，不显示集数
  var m=/^(.*?)\s+(第[^\s]+集)$/.exec(t||'');
  titleEl.textContent=m?m[1]:(t||'');
  epEl.textContent='';
}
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
// 静止淡出（PandaTv wake/idle：PLAYER_IDLE_MS=2500，暂停时不淡出）
function hideControls(){
  wrap.setAttribute('data-idle','');
  speedMenu.style.display='none';
  document.getElementById('pictureMenu').style.display='none';
  post('controls',{visible:false});
}
function showControls(){
  if(locked)return;
  wrap.removeAttribute('data-idle');
  post('controls',{visible:true});
  clearTimeout(hideTimer);
  hideTimer=setTimeout(function(){
    if(v.paused||locked)return;
    if(speedMenu.style.display==='block'||document.getElementById('pictureMenu').style.display==='block'||seekDrag!==null){showControls();return;}
    hideControls();
  },2500);
}
function controlsVisible(){return !wrap.hasAttribute('data-idle');}
var seekDrag=null; // 拖动进度条的目标秒数（他的 timelineDrag）
function paintSeek(position){
  var dur=isFinite(v.duration)?v.duration:0;
  var ratio=dur>0?Math.max(0,Math.min(1,position/dur)):0;
  document.getElementById('seekPlayed').style.transform='scaleX('+ratio+')';
  document.getElementById('seekCursor').style.transform='translateX('+(ratio*100)+'%)';
  document.getElementById('timeCur').textContent=fmt(position);
  document.getElementById('timeDur').textContent=fmt(dur);
  // 缓冲段（他的 seek__buffer），签名不变不重建 DOM
  var sig='';
  if(dur>0){try{for(var i=0;i<v.buffered.length;i++)sig+=v.buffered.start(i).toFixed(1)+'-'+v.buffered.end(i).toFixed(1)+',';}catch(e){}}
  if(sig!==paintSeek._bufSig){
    paintSeek._bufSig=sig;
    var track=document.getElementById('seekTrack');
    Array.prototype.forEach.call(track.querySelectorAll('.seek__buffer'),function(el){el.remove();});
    if(dur>0){try{
      for(var j=0;j<v.buffered.length;j++){
        var b=document.createElement('i');b.className='seek__buffer';
        b.style.left=(v.buffered.start(j)/dur*100)+'%';
        b.style.width=((v.buffered.end(j)-v.buffered.start(j))/dur*100)+'%';
        track.insertBefore(b,document.getElementById('seekPlayed'));
      }
    }catch(e){}}
  }
}
function updateUI(){
  playBtn.innerHTML=v.paused?ICONS.play:ICONS.pause;
  if(v.paused)wrap.setAttribute('data-paused','');else wrap.removeAttribute('data-paused');
  if(seekDrag===null)paintSeek(v.currentTime||0);
}
var lastUI=0,uiRaf=0;
function uiLoop(){
  uiRaf=0;
  if(v.paused||v.ended||document.hidden)return;
  if(seekDrag===null)paintSeek(v.currentTime||0);
  uiRaf=requestAnimationFrame(uiLoop);
}
function startUILoop(){if(!uiRaf&&!v.paused)uiRaf=requestAnimationFrame(uiLoop);}
v.addEventListener('playing',startUILoop);
v.addEventListener('play',startUILoop);
v.addEventListener('timeupdate',function(){
  var nowUI=Date.now();
  if(nowUI-lastUI>250||v.paused){lastUI=nowUI;updateUI();}
  var now=Date.now();
  if(now-lastPost>500){lastPost=now;post('time');}
});
v.addEventListener('play',function(){updateUI();post('state');showControls();});
v.addEventListener('pause',function(){updateUI();post('state');showControls();});
v.addEventListener('waiting',function(){wrap.setAttribute('data-waiting','');post('loading');});
v.addEventListener('playing',function(){wrap.removeAttribute('data-waiting');post('ready');});
v.addEventListener('canplay',function(){wrap.removeAttribute('data-waiting');});
v.addEventListener('ended',function(){updateUI();post('ended');});
v.addEventListener('error',function(){wrap.removeAttribute('data-waiting');post('error');},true);
v.addEventListener('durationchange',updateUI);
// 进度条拖动（PandaTv Player.tsx seek 指针逻辑：捕获指针、rAF 合并 move、松手跳转、气泡显时）
var seekPointer=null,seekDragFrame=0,seekDragPending=null;
function seekRatio(e){
  var r=progress.getBoundingClientRect();
  return Math.max(0,Math.min(1,(e.clientX-r.left)/r.width));
}
progress.addEventListener('pointerdown',function(e){
  if(!e.isPrimary||e.button!==0&&e.pointerType==='mouse'||seekPointer!==null)return;
  if(!isFinite(v.duration)||v.duration<=0)return;
  try{progress.setPointerCapture(e.pointerId);}catch(err){}
  seekPointer=e.pointerId;
  var p=seekRatio(e);
  progress.style.setProperty('--h',(p*100)+'%');
  document.getElementById('seekTip').textContent=fmt(p*v.duration);
  seekDrag=p*v.duration;paintSeek(seekDrag);
  progress.setAttribute('data-dragging','');
  showControls();
});
progress.addEventListener('pointermove',function(e){
  if(!e.isPrimary||seekPointer!==e.pointerId)return;
  seekDragPending={x:e.clientX,y:e.clientY};
  if(seekDragFrame)return;
  seekDragFrame=requestAnimationFrame(function(){
    seekDragFrame=0;
    var pending=seekDragPending;seekDragPending=null;
    if(!pending||seekPointer===null)return;
    var p=seekRatio(pending);
    progress.style.setProperty('--h',(p*100)+'%');
    document.getElementById('seekTip').textContent=fmt(p*v.duration);
    seekDrag=p*v.duration;paintSeek(seekDrag);
  });
});
function endSeekDrag(e,commit){
  if(seekPointer===null||e.pointerId!==seekPointer)return;
  seekPointer=null;
  if(seekDragFrame)cancelAnimationFrame(seekDragFrame);
  seekDragFrame=0;seekDragPending=null;
  progress.removeAttribute('data-dragging');
  if(commit&&seekDrag!==null)v.currentTime=seekDrag;
  seekDrag=null;updateUI();showControls();
}
progress.addEventListener('pointerup',function(e){endSeekDrag(e,true);});
progress.addEventListener('pointercancel',function(e){endSeekDrag(e,false);});
progress.addEventListener('lostpointercapture',function(e){endSeekDrag(e,false);});
document.getElementById('bigplay').onclick=function(){v.play();};
playBtn.onclick=function(){v.paused?v.play():v.pause();};
document.getElementById('back').onclick=function(){if(controlsVisible()&&!locked)post('back');};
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
  document.getElementById('picture').textContent=pictureMode==='cover'?'填充':pictureMode==='fill'?'拉伸':'画面';
  Array.prototype.forEach.call(document.querySelectorAll('.pmItem'),function(d){
    var on=d.getAttribute('data-mode')===pictureMode;
    d.classList.toggle('on',on);
    d.querySelector('.pmCheck').innerHTML=on?ICONS.check:'';
    if(on)d.setAttribute('data-checked','');else d.removeAttribute('data-checked');
  });
}
document.getElementById('picture').onclick=function(){
  var m=document.getElementById('pictureMenu');
  m.style.display=m.style.display==='block'?'none':'block';
  showControls();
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
var locked=false,unlockTimer=null;
function setLocked(on){
  locked=on;
  if(on){
    wrap.setAttribute('data-locked','');
    document.getElementById('lockShield').style.display='block';
    document.getElementById('unlock').style.display='none';
    post('controls',{visible:false});
  }else{
    wrap.removeAttribute('data-locked');
    document.getElementById('lockShield').style.display='none';
    document.getElementById('unlock').style.display='none';
    showControls();
  }
}
// 锁屏后轻点画面只亮出解锁键 2.5 秒（他的 LockedScreen reveal）
document.getElementById('lockShield').onclick=function(){
  var u=document.getElementById('unlock');
  u.style.display='grid';
  clearTimeout(unlockTimer);
  unlockTimer=setTimeout(function(){u.style.display='none';},2500);
};
document.getElementById('lockBtn').onclick=function(){setLocked(true);};
document.getElementById('unlock').onclick=function(){setLocked(false);};
window.__setEpisodesVisible=function(show){
  document.getElementById('episodes').style.display=show?'':'none';
};
function syncDanmakuBtn(){
  // 他的弹幕键：开启时竹青色（player__danmu-btn--on），文字恒为「弹幕」
  if(danmakuOn)danmakuBtn.setAttribute('data-on','');
  else danmakuBtn.removeAttribute('data-on');
}
danmakuBtn.addEventListener('click',function(e){
  e.stopPropagation();
  post('danmakuSettings');
  showControls();
});
var rates=[0.75,1,1.25,1.5,2];
rates.forEach(function(r){
  var d=document.createElement('div');
  d.className='menu__item';
  d.innerHTML='<span>'+(Number.isInteger(r)?r.toFixed(1):r)+'x</span><span class="menu__check"></span>';
  d.dataset.rate=r;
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
  if(typeof gestureBoosting!=='undefined'&&gestureBoosting)return; // 长按倍速中不覆盖（PandaTv 手势）
  var eff=targetRate;
  if(targetRate>2&&!v.paused){
    var ahead=bufferedAhead();
    // 3x 缓冲不足时先以 2x 播攒缓冲，够 15 秒再升 3x；不做连续降速，避免速率震荡卡顿
    if(ahead<8)eff=1.5;
    else if(ahead<15)eff=2;
  }
  try{v.preservesPitch=true;v.webkitPreservesPitch=true;}catch(e){} // 快进/倍速保持原声调，声音不变
  if(Math.abs(v.playbackRate-eff)>0.01)v.playbackRate=eff;
}
setInterval(applyRate,2000);
v.addEventListener('waiting',applyRate);
v.addEventListener('stalled',applyRate);
v.addEventListener('playing',applyRate);
v.addEventListener('canplaythrough',applyRate);
speedBtn.onclick=function(){
  speedMenu.style.display=speedMenu.style.display==='block'?'none':'block';
  Array.prototype.forEach.call(speedMenu.children,function(d){
    var on=parseFloat(d.dataset.rate)===targetRate;
    if(on)d.setAttribute('data-checked','');else d.removeAttribute('data-checked');
    d.querySelector('.menu__check').innerHTML=on?ICONS.check:'';
  });
};
document.addEventListener('contextmenu',function(e){e.preventDefault();});
document.addEventListener('selectstart',function(e){e.preventDefault();});
// ===== 播放器手势（移植自 PandaTv src/renderer/player-gestures.ts，MIT License）=====
// 判定阈值与他的代码一致：长按 400ms 临时 2 倍速（SPEEDS 最后一档）、
// 移动阈值 12px、双击窗口 280ms 且两次落点距离 <44px、
// 横滑须 |dx| >= |dy|*1.4，整屏宽最多 120 秒（不超过片长），松手才跳转，
// 轻点立即显隐控制栏（不等待双击确认）。双击落点分区沿用 CatTV：
// 左 40% 快退 10 秒、右 40% 快进 10 秒、中间暂停/继续（他原版双击任意位置暂停/继续）。
var HOLD_MS=400,MOVE_THRESHOLD=12,DOUBLE_TAP_MS=280,HOLD_RATE=2;
function isDoubleTap(previous,x,y,now){
  return now-previous.time<DOUBLE_TAP_MS&&Math.hypot(previous.x-x,previous.y-y)<44;
}
var gestureContact=null;   // {pointer,bounds,startedPaused,x,y,start,time,hold,restoreRate,restoreDefaultRate,target}
var gestureLastTap=null;   // {time,x,y}
var gesturePreviewFrame=0;
var gesturePointers={};    // pointerId -> {x,y}（双指按下时取消单指手势；他的双指缩放未移植）
var gestureBoosting=false; // 长按倍速中（applyRate 见此标志不覆盖 playbackRate）
var gesturePill=document.getElementById('gesturePill');
function showSwipePreview(position,delta){
  // 他的横滑预览胶囊：图标 + 目标时间 + ±秒数
  gesturePill.removeAttribute('data-speed');
  gesturePill.innerHTML=ICONS[delta<0?'rewind':'forward']+'<time>'+fmt(position)+'</time><span>'+(delta>0?'+':'')+delta+'秒</span>';
  gesturePill.style.display='flex';
  wrap.setAttribute('data-gesturing','');
}
function showSpeedPill(){
  gesturePill.setAttribute('data-speed','');
  gesturePill.innerHTML=ICONS.forward+'<span>'+HOLD_RATE+'x 快进中</span>';
  gesturePill.style.display='flex';
  wrap.setAttribute('data-gesturing','');
}
function hideGestureTip(){
  gesturePill.style.display='none';
  gesturePill.removeAttribute('data-speed');
  wrap.removeAttribute('data-gesturing');
}
function cancelGesturePreview(){
  if(gesturePreviewFrame)cancelAnimationFrame(gesturePreviewFrame);
  gesturePreviewFrame=0;
}
function cancelSingleContact(){
  gestureLastTap=null;
  cancelGesturePreview();
  var current=gestureContact;
  if(!current)return;
  gestureContact=null;
  clearTimeout(current.hold);
  if(current.restoreRate!==undefined){
    v.defaultPlaybackRate=current.restoreDefaultRate!==undefined?current.restoreDefaultRate:current.restoreRate;
    gestureBoosting=false;
    targetRate=current.restoreTargetRate;
    applyRate();
    hideGestureTip();
  }
  if(current.target!==undefined)hideGestureTip();
}
function cancelPlayerGesture(){
  cancelSingleContact();
  gesturePointers={};
  hideGestureTip();
}
// 他原版的中断条件：别处按下、页面隐藏/失焦、暂停、resize（倍速中除外）、emptied
document.addEventListener('pointerdown',function(e){if(e.target!==v)cancelPlayerGesture();},true);
document.addEventListener('visibilitychange',function(){if(document.hidden)cancelPlayerGesture();});
window.addEventListener('pagehide',cancelPlayerGesture);
window.addEventListener('blur',cancelPlayerGesture);
window.addEventListener('resize',function(){
  if(!gestureContact||gestureContact.restoreRate===undefined)cancelPlayerGesture();
});
v.addEventListener('touchstart',function(e){
  // 长按时抑制系统呼出/预览胶囊（他原版 suppressCallout）
  if((gestureContact||e.touches.length>=2)&&e.cancelable)e.preventDefault();
},{passive:false});
v.addEventListener('ratechange',function(){
  if(gestureContact&&gestureContact.restoreRate!==undefined&&!v.paused&&!v.ended&&v.playbackRate!==HOLD_RATE)
    v.playbackRate=HOLD_RATE;
});
v.addEventListener('pause',function(){
  if(v.paused&&!(gestureContact&&gestureContact.startedPaused))cancelPlayerGesture();
});
v.addEventListener('emptied',cancelPlayerGesture);
v.addEventListener('pointerdown',function(e){
  if(locked||(e.pointerType==='mouse'&&e.button!==0))return;
  gesturePointers[e.pointerId]={x:e.clientX,y:e.clientY};
  if(Object.keys(gesturePointers).length>=2){cancelSingleContact();return;}
  if(!e.isPrimary)return;
  var current={
    pointer:e.pointerId,bounds:v.getBoundingClientRect(),
    startedPaused:v.paused,x:e.clientX,y:e.clientY,
    start:v.currentTime,time:Date.now()
  };
  gestureContact=current;
  try{v.setPointerCapture(e.pointerId);}catch(err){}
  if(v.paused||v.playbackRate>=HOLD_RATE)return;
  current.hold=setTimeout(function(){
    if(gestureContact!==current||v.paused||v.ended||v.seeking||v.readyState<2)return;
    gestureLastTap=null;
    // 只覆盖当前播放速度，保存的倍速设置不受影响（他原版注释）
    current.restoreRate=v.playbackRate;
    current.restoreDefaultRate=v.defaultPlaybackRate;
    current.restoreTargetRate=targetRate;
    gestureBoosting=true;
    v.defaultPlaybackRate=HOLD_RATE;
    v.playbackRate=HOLD_RATE;
    showSpeedPill();
  },HOLD_MS);
});
v.addEventListener('pointermove',function(e){
  if(gesturePointers[e.pointerId])gesturePointers[e.pointerId]={x:e.clientX,y:e.clientY};
  var current=gestureContact;
  if(!current||current.pointer!==e.pointerId)return;
  var bounds=current.bounds,x=e.clientX,y=e.clientY;
  if(x<bounds.left||x>bounds.right||y<bounds.top||y>bounds.bottom){cancelPlayerGesture();return;}
  if(current.restoreRate!==undefined)return; // 长按倍速中移动不取消（他原版）
  var dx=x-current.x,dy=y-current.y;
  if(current.target===undefined){
    if(Math.max(Math.abs(dx),Math.abs(dy))<MOVE_THRESHOLD)return;
    if(Math.abs(dx)<Math.abs(dy)*1.4||!isFinite(v.duration)||v.duration<=0){cancelPlayerGesture();return;}
    clearTimeout(current.hold);
    gestureLastTap=null;
  }
  // 整屏宽最多两分钟，且不超过片长本身（他原版）
  var offset=Math.round(dx/bounds.width*Math.min(120,v.duration));
  var position=Math.max(0,Math.min(current.start+offset,v.duration-0.1));
  if(position===current.target)return;
  current.target=position;
  if(!gesturePreviewFrame)gesturePreviewFrame=requestAnimationFrame(function(){
    gesturePreviewFrame=0;
    var target=current.target;
    showSwipePreview(target,Math.round(target-current.start));
  });
});
function flashSeekTip(id){
  showOsd(id==='seekBack'?'rewind':'forward','10秒');
}
v.addEventListener('pointerup',function(e){
  delete gesturePointers[e.pointerId];
  var current=gestureContact;
  if(!current||current.pointer!==e.pointerId)return;
  var previous=gestureLastTap;
  var wasBoosting=current.restoreRate!==undefined;
  cancelSingleContact();
  if(locked||wasBoosting)return;
  if(current.target!==undefined){
    if(current.target!==current.start){v.currentTime=current.target;showControls();}
    return;
  }
  var now=Date.now();
  if(now-current.time>=HOLD_MS)return;
  if(previous&&isDoubleTap(previous,current.x,current.y,now)){
    var ratio=current.x/wrap.clientWidth;
    if(ratio<0.4){v.currentTime=Math.max(0,v.currentTime-10);flashSeekTip('seekBack');}
    else if(ratio>0.6){v.currentTime=v.currentTime+10;flashSeekTip('seekFwd');}
    else v.paused?v.play():v.pause();
    showControls();
    return;
  }
  // 第一次轻点立即反馈显隐；第二次轻点（双击）执行快退/快进并唤出控制栏（他原版）
  if(!controlsVisible())showControls();
  else hideControls();
  gestureLastTap={time:now,x:current.x,y:current.y};
});
v.addEventListener('pointercancel',cancelPlayerGesture);
v.addEventListener('lostpointercapture',function(){if(gestureContact)cancelSingleContact();});
window.__load=function(url,resume,rate,title,showBack,showLines,dm){
  // 先起播再做 UI/弹幕：任何界面代码出错都不能挡住播放（Build #232 影视播不出修复）
  try{
    v.preload='auto';
    v.src=url;
    v.load();
    var onMeta=function(){
      v.removeEventListener('loadedmetadata',onMeta);
      try{if(resume>5&&isFinite(v.duration)&&resume<v.duration-5)v.currentTime=resume;}catch(e){}
      try{updateUI();}catch(e){}
    };
    v.addEventListener('loadedmetadata',onMeta);
    var p=v.play();
    if(p&&p.catch)p.catch(function(){
      try{wrap.removeAttribute('data-waiting');updateUI();showControls();}catch(e){}
    });
  }catch(e){
    try{v.src=url;v.play();}catch(e2){}
  }
  try{
    setTitleText(title);
    document.getElementById('back').style.display=showBack?'':'none';
    document.getElementById('lines').style.display=showLines?'':'none';
    danmakuOn=dm!==false;
    cancelPlayerGesture();
    if(typeof dmEngine!=='undefined')dmEngine.reset(resume>5?resume:0);
    syncDanmakuBtn();
    wrap.setAttribute('data-waiting','');
    applyPictureFill();
    targetRate=rate||1;applyRate();
    speedBtn.textContent=(rate&&rate!==1)?(Number.isInteger(rate)?rate.toFixed(1):rate)+'x':'倍速';
    showControls();
  }catch(e){}
};
window.__setTitle=function(t){setTitleText(t);};
window.__setAccent=function(hex){
  if(hex)document.documentElement.style.setProperty('--accent',hex);
};
window.__setLinesVisible=function(show){
  document.getElementById('lines').style.display=show?'':'none';
};
window.__play=function(){v.play();};
window.__pause=function(){v.pause();};
window.__stop=function(){
  // 先停声再清理：cancelPlayerGesture/dmDispose 任一抛错都不能挡住 pause
  // （dmEngine 等变量在脚本后段才赋值，中途出错时 dmDispose 会抛 ReferenceError）
  try{v.pause();v.muted=true;
    if(v.webkitSetPresentationMode)v.webkitSetPresentationMode('inline');
    v.removeAttribute('src');v.load();}catch(e){}
  try{cancelPlayerGesture();}catch(e){}
  try{dmDispose();}catch(e){}
};
window.__seek=function(t){if(isFinite(v.duration))v.currentTime=Math.max(0,Math.min(t,v.duration));else v.currentTime=Math.max(0,t);};
window.__setRate=function(r){
  // 选倍速时清掉长按倍速残留状态，避免 ratechange 把速率拽回 2x / applyRate 被 gestureBoosting 挡住
  if(typeof cancelPlayerGesture==='function')cancelPlayerGesture();
  gestureBoosting=false;
  targetRate=r;
  try{v.defaultPlaybackRate=r;}catch(e){}
  applyRate();
  speedBtn.textContent=r===1?'倍速':(Number.isInteger(r)?r.toFixed(1):r)+'x';
  post('rate',{rate:r});
};
window.__setDanmaku=function(on){
  danmakuOn=!!on;syncDanmakuBtn();
  dmSetEnabled(danmakuOn);
};
window.__fullscreen=function(){
  post('fullscreen');
};
window.__pip=function(){
  if(v.webkitSetPresentationMode)v.webkitSetPresentationMode('picture-in-picture');
};
// ===== 弹幕引擎（移植自 PandaTv src/renderer/danmu-engine.ts，MIT License）=====
// 他的移动端用 danmu.js（第三方 DOM 引擎）+ danmu-lanes.ts 轨道守卫，桌面端用
// 自写 Canvas DanmuEngine；这里移植自写引擎：轨道分配、同轨间距 MIN_LANE_GAP_PX、
// 追尾判定 canFollow、发射时机（迟到 >0.8 秒丢弃、单帧最多发射 12 条、在屏上限 80）、
// 滚动时长 8.5/速度倍率、固定弹幕 4 秒、seek 跳变重置（二分定位 cursor）。
// 驱动方式移植自 DanmuOverlay.tsx：rAF 平滑时钟 frameTime + 暂停/等待停循环。
// 原生注入接口不变：__setDanmakuItems([time,text,color,mode])、
// __setDanmakuSettings({fontSize,opacity,area,speed,colorMode,blockWords})、__setDanmaku(on)。
// 注意 CatTV 的 speed 存的是滚动时长秒（1x=8 秒），换算成他的速度倍率 8.5/时长，
// 使实际滚动时长与设置一致。
var dmCanvas=document.createElement('canvas');
dmCanvas.id='danmakuCanvas';
// spinner 在 .player__center 里、不是 wrap 直接子节点，insertBefore(dmCanvas,spinner)
// 会抛 NotFoundError 把整个脚本后段（注入接口/循环）打断，弹幕永远不出来。
// 插到 .player__center 前（wrap 直接子节点），z-index:3 在 shade(2) 上、控件(5) 下。
wrap.insertBefore(dmCanvas,document.querySelector('.player__center'));
var dmCtx=dmCanvas.getContext('2d');
var dmSettings={fontSize:15,opacity:1,area:0.5,speed:8,colorMode:'original',blockWords:[]};
var dmCachedOptions=null,dmOptionsDirty=true,dmDpr=1;
function dmRenderOptions(){
  if(!dmOptionsDirty&&dmCachedOptions)return dmCachedOptions;
  dmOptionsDirty=false;
  // danmu-layout.ts renderOptions 移动端字号缩放：按画面宽 720 基准，0.75~1
  var scale=Math.max(0.75,Math.min(1,wrap.clientWidth/720));
  dmCachedOptions={
    opacity:dmSettings.opacity,
    fontSize:Math.round(dmSettings.fontSize*scale),
    area:dmSettings.area,
    speed:Math.max(0.5,Math.min(2,8.5/Math.max(1,dmSettings.speed))),
    colorMode:dmSettings.colorMode,
    blockWords:dmSettings.blockWords
  };
  return dmCachedOptions;
}
var MAX_ACTIVE_ITEMS=80;
var FIXED_DURATION_SEC=4.0;
var SCROLL_BASE_DURATION_SEC=8.5;
var MIN_LANE_GAP_PX=28;
var MAX_MEASURE_CACHE=1024;
function displayFontSize(size){return Math.max(12,Math.min(36,size));}
var DANMU_PALETTE=[
  '#ff919e','#ffbd80','#f5e77a','#b4e885','#7be5ae','#79e3df',
  '#83d0ff','#a6bbff','#c9a8ff','#f0a6e8'
];
function laneLimit(mode,layout){return mode===1?layout.upperLanes:Math.min(layout.upperLanes,6);}
function laneRow(mode,lane,layout){return mode===4?layout.laneCount-1-lane:lane;}
function overlapsAvoidBand(row,layout){
  if(layout.avoidTop===undefined||layout.avoidBottom===undefined)return false;
  var rowTop=layout.top+row*layout.lineHeight;
  return rowTop+layout.lineHeight>layout.avoidTop&&rowTop<layout.avoidBottom;
}
function effectiveLaneLimit(mode,layout){
  var target=laneLimit(mode,layout);
  if(layout.avoidTop===undefined||layout.avoidBottom===undefined)return target;
  var clear=0;
  for(var lane=0;lane<layout.laneCount;lane++){
    if(!overlapsAvoidBand(laneRow(mode,lane,layout),layout)){
      clear++;
      if(clear===target)return lane+1;
    }
  }
  return layout.laneCount;
}
function canFollow(previous,x,vx){
  if(previous.mode!==1)return false;
  var right=previous.x+previous.width;
  return right<=0||(x-right>=MIN_LANE_GAP_PX&&x-vx*right/previous.vx>=MIN_LANE_GAP_PX);
}
function colorIntToHex(color){
  var safe=isFinite(color)?Math.max(0,Math.min(0xffffff,Math.floor(color))):0xffffff;
  return '#'+('000000'+safe.toString(16)).slice(-6);
}
function resolveDanmuColor(rawColor,paletteColor,mode){
  if(mode==='white')return '#ffffff';
  return mode==='original'?colorIntToHex(rawColor):paletteColor;
}
function normalizeBlockWords(words){
  if(!words||!words.length)return [];
  var out=[],seen={};
  for(var i=0;i<words.length;i++){
    var word=String(words[i]).trim().toLowerCase();
    if(!word||seen[word])continue;
    seen[word]=true;out.push(word);
  }
  return out;
}
function isDanmuBlocked(text,normalizedBlockWords){
  if(!normalizedBlockWords.length)return false;
  var lower=text.toLowerCase();
  for(var i=0;i<normalizedBlockWords.length;i++)
    if(lower.indexOf(normalizedBlockWords[i])>=0)return true;
  return false;
}
function lowerBoundComment(comments,targetTime){
  var lo=0,hi=comments.length;
  while(lo<hi){
    var mid=(lo+hi)>>>1;
    if(comments[mid][0]<targetTime)lo=mid+1;else hi=mid;
  }
  return lo;
}
// 轻量、少分配的弹幕布局与 Canvas2D 渲染器（他原版类注释）：
// 不产生 DOM 节点抖动，在屏条数有界，任意 seek 为 O(log N)。
function DanmuEngine(){
  this.comments=[];      // [time,mode,color,text] 元组（他的 DanmuTuple 顺序）
  this.cursor=0;
  this.lastVideoTime=-1;
  this.active=[];
  this.lanes=[];
  this.layout=null;
  this.colorMode='original';
  this.widthCache={};
  this.widthCacheSize=0;
  this.cachedFontSize=0;
  this.lastClearedEmpty=true;
  this.blockWordsKey='';
  this.normalizedBlocks=[];
}
DanmuEngine.prototype.setComments=function(comments,currentVideoTime){
  this.comments=comments;
  this.reset(currentVideoTime||0);
};
DanmuEngine.prototype.reset=function(videoTime){
  videoTime=videoTime||0;
  this.active.length=0;
  this.lanes.length=0;
  this.lastVideoTime=videoTime;
  this.cursor=lowerBoundComment(this.comments,Math.max(0,videoTime));
};
DanmuEngine.prototype.dispose=function(){
  this.comments=[];
  this.active.length=0;
  this.lanes.length=0;
  this.widthCache={};this.widthCacheSize=0;
};
DanmuEngine.prototype.syncBlockWords=function(words){
  var key=words&&words.length?words.join('\u0000'):'';
  if(key!==this.blockWordsKey){
    this.blockWordsKey=key;
    this.normalizedBlocks=normalizeBlockWords(words);
  }
  return this.normalizedBlocks;
};
DanmuEngine.prototype.measureTextWidth=function(text,fontSize,measure){
  if(this.cachedFontSize!==fontSize){
    this.widthCache={};this.widthCacheSize=0;
    this.cachedFontSize=fontSize;
  }
  var hit=this.widthCache[text];
  if(hit!==undefined)return hit;
  var width=measure?measure(text):text.length*fontSize*0.92;
  if(this.widthCacheSize>=MAX_MEASURE_CACHE){
    for(var k in this.widthCache){delete this.widthCache[k];this.widthCacheSize--;break;}
  }
  this.widthCache[text]=width;this.widthCacheSize++;
  return width;
};
DanmuEngine.prototype.arrange=function(width,height,options,videoTime,dt,measure){
  var fontSize=displayFontSize(options.fontSize);
  var lineHeight=Math.round(fontSize*1.38);
  var maxPadding=Math.max(0,(height-lineHeight)/2);
  var defaultPadding=Math.min(Math.max(12,Math.round(height*0.04)),maxPadding);
  var top=options.topPadding!==undefined?options.topPadding:defaultPadding;
  var bottom=options.bottomPadding!==undefined?options.bottomPadding:defaultPadding;
  var usableHeight=Math.max(0,height-top-bottom);
  var laneCount=Math.floor(usableHeight/lineHeight);
  var upperLanes=Math.min(laneCount,Math.max(1,Math.floor(usableHeight*Math.max(0.2,Math.min(1,options.area))/lineHeight)));
  var speed=Math.max(0.5,Math.min(2,options.speed));
  var avoidTop=options.avoidBand&&options.avoidBand.bottom>options.avoidBand.top?options.avoidBand.top:undefined;
  var avoidBottom=avoidTop!==undefined?options.avoidBand.bottom:undefined;
  var previous=this.layout;
  var layout=previous&&previous.width===width&&previous.fontSize===fontSize&&previous.top===top&&
    previous.laneCount===laneCount&&previous.upperLanes===upperLanes&&previous.speed===speed&&
    previous.avoidTop===avoidTop&&previous.avoidBottom===avoidBottom
    ?previous
    :{width:width,fontSize:fontSize,lineHeight:lineHeight,top:top,laneCount:laneCount,
      upperLanes:upperLanes,speed:speed,avoidTop:avoidTop,avoidBottom:avoidBottom};
  this.layout=layout;
  var blocks=this.syncBlockWords(options.blockWords);
  var colorMode=options.colorMode||'original';
  var recolor=colorMode!==this.colorMode;
  this.colorMode=colorMode;
  this.lanes.length=0;
  var limit1=effectiveLaneLimit(1,layout),limit4=effectiveLaneLimit(4,layout),limit5=effectiveLaneLimit(5,layout);
  var kept=0,deferred=[];
  for(var i=0;i<this.active.length;i++){
    var item=this.active[i];
    if(item.lane>=(item.mode===1?limit1:item.mode===4?limit4:limit5)||isDanmuBlocked(item.text,blocks))continue;
    if(item.mode===1){
      item.x-=item.vx*dt;
      if(item.x+item.width<-16)continue;
    }else if(item.expireVideoTime<=videoTime)continue;
    var row=laneRow(item.mode,item.lane,layout);
    if(layout!==previous&&previous){
      // 画面或字号变化时保持弹幕在行程中的相对位置（他原版）
      var progress=(previous.width-item.x)/(previous.width+item.width);
      if(fontSize!==previous.fontSize)item.width=this.measureTextWidth(item.text,fontSize,measure);
      var travel=width+item.width;
      item.x=item.mode===1?width-progress*travel:Math.max(8,(width-item.width)/2);
      if(item.mode===1)item.vx=travel*speed/SCROLL_BASE_DURATION_SEC;
      if(overlapsAvoidBand(row,layout)){deferred.push(item);continue;}
      item.y=top+row*lineHeight;
      var occupant=this.lanes[row];
      if(occupant&&(item.mode!==1||!canFollow(occupant,item.x,item.vx)))continue;
    }
    if(recolor)item.colorHex=resolveDanmuColor(item.rawColor,item.paletteColor,colorMode);
    this.lanes[row]=item;
    this.active[kept++]=item;
  }
  for(var d=0;d<deferred.length;d++){
    var ditem=deferred[d];
    var relocated=this.allocateLane(ditem.mode,layout,ditem.x,ditem.vx);
    if(relocated<0)continue;
    var drow=laneRow(ditem.mode,relocated,layout);
    ditem.lane=relocated;
    ditem.y=top+drow*lineHeight;
    if(recolor)ditem.colorHex=resolveDanmuColor(ditem.rawColor,ditem.paletteColor,colorMode);
    this.lanes[drow]=ditem;
    this.active[kept++]=ditem;
  }
  this.active.length=kept;
  return layout;
};
DanmuEngine.prototype.allocateLane=function(mode,layout,x,vx){
  var limit=effectiveLaneLimit(mode,layout);
  var hasClear=false,fallback=-1;
  for(var lane=0;lane<limit;lane++){
    var row=laneRow(mode,lane,layout);
    var blocked=overlapsAvoidBand(row,layout);
    if(!blocked)hasClear=true;
    var occupant=this.lanes[row];
    if(occupant&&(mode!==1||!canFollow(occupant,x,vx)))continue;
    if(!blocked)return lane;
    if(fallback<0)fallback=lane;
  }
  return hasClear?-1:fallback;
};
DanmuEngine.prototype.step=function(videoTime,viewportWidth,viewportHeight,options,measure){
  if(viewportWidth<=0||viewportHeight<=0||!this.comments.length){
    this.active.length=0;
    return this.active;
  }
  var colorMode=options.colorMode||'original';
  var blocks=this.syncBlockWords(options.blockWords);
  // 长按倍速松手/缓冲恢复时平滑时钟可能小幅回退（<0.6 秒）：只冻结一帧，
  // 不能 reset——reset 会清掉在屏弹幕再集中重发+重建 sprite，正是松手后卡顿的来源。
  // 真 seek 的回退由 seeked 事件显式 reset，这里只认大跳变。
  var jumped=this.lastVideoTime<0||videoTime<this.lastVideoTime-0.6||videoTime-this.lastVideoTime>1.5;
  if(jumped)this.reset(videoTime);
  var dt=jumped?0:Math.max(0,Math.min(1.5,videoTime-this.lastVideoTime));
  this.lastVideoTime=Math.max(this.lastVideoTime,videoTime);
  var layout=this.arrange(viewportWidth,viewportHeight,options,videoTime,dt,measure);
  var duration=SCROLL_BASE_DURATION_SEC/layout.speed;
  // 同屏上限自适应：字号越大/轨道越少上限越低（字号30半屏约45条），避免满屏绘制卡顿
  var maxActive=Math.max(24,Math.min(MAX_ACTIVE_ITEMS,layout.upperLanes*5));
  if(layout.fontSize>=26)maxActive=Math.min(maxActive,48);
  else if(layout.fontSize>=22)maxActive=Math.min(maxActive,60);
  var maxSpawn=maxActive>=60?6:4; // 每帧少发几条，摊开 sprite 创建，避免集中发射掉帧
  var spawnedThisTick=0;
  while(this.cursor<this.comments.length){
    var tuple=this.comments[this.cursor];
    if(tuple[0]>videoTime)break;
    this.cursor++;
    if(videoTime-tuple[0]>0.8)continue; // 落后太多或已达在屏上限的过期弹幕丢弃
    if(this.active.length>=maxActive||spawnedThisTick>=maxSpawn)continue;
    var t=tuple[0],mode=tuple[1],color=tuple[2],text=tuple[3];
    if(blocks.length&&isDanmuBlocked(text,blocks))continue;
    var itemWidth=this.measureTextWidth(text,layout.fontSize,measure);
    var scrolling=mode===1;
    var vx=scrolling?(viewportWidth+itemWidth)/duration:0;
    var x=scrolling?viewportWidth-vx*(videoTime-t):Math.max(8,(viewportWidth-itemWidth)/2);
    var lane=this.allocateLane(mode,layout,x,vx);
    if(lane<0)continue;
    var row=laneRow(mode,lane,layout);
    var paletteColor=DANMU_PALETTE[Math.floor(Math.random()*DANMU_PALETTE.length)];
    var item={
      text:text,rawColor:color,paletteColor:paletteColor,
      colorHex:resolveDanmuColor(color,paletteColor,colorMode),
      mode:mode,lane:lane,width:itemWidth,x:x,
      y:layout.top+row*layout.lineHeight,vx:vx,
      expireVideoTime:t+(scrolling?duration:FIXED_DURATION_SEC)
    };
    this.lanes[row]=item;
    this.active.push(item);
    spawnedThisTick++;
  }
  return this.active;
};
var dmSpriteCache={},dmSpriteCacheSize=0,dmSpriteBudget=0;
DanmuEngine.prototype.spriteFor=function(item,options){
  // 离屏预渲染：文字+阴影只画一次，之后每帧 drawImage。
  // 原来每帧 fillText+shadowBlur 是 WKWebView Canvas 最贵的操作，满屏必卡。
  var fontSize=displayFontSize(options.fontSize);
  var key=fontSize+'|'+item.colorHex+'|'+dmDpr;
  if(item.sprite&&item.spriteKey===key)return item.sprite;
  if(item.width>900){item.sprite=null;item.spriteKey=key;return null;}
  // 相同文本+颜色复用 sprite（哈哈哈/前排等高频弹幕），免重复建 canvas
  var cacheKey=key+'|'+item.text;
  var cached=dmSpriteCache[cacheKey];
  if(cached){item.sprite=cached.c;item.spriteKey=key;item.spritePad=cached.pad;
    item.spriteCssW=cached.w;item.spriteCssH=cached.h;return cached.c;}
  // 单帧新建 sprite 限额：超额的这帧先不画，下一帧再建，摊开分配开销
  if(dmSpriteBudget<=0)return undefined;
  dmSpriteBudget--;
  var pad=8;
  var c=document.createElement('canvas');
  var g=c.getContext('2d');
  g.font='500 '+fontSize+'px "Inter Variable","Noto Sans SC Variable","PingFang SC","Microsoft YaHei UI",sans-serif';
  // 以 sprite 自身字体实测为准：主画布 resize 后字体会被重置，
  // item.width 可能按小字体测出偏小，sprite 太窄会把右边文字裁掉一半。
  var realW=g.measureText(item.text).width;
  if(realW>item.width)item.width=realW;
  var cssW=Math.ceil(item.width)+pad*2,cssH=fontSize+pad*2;
  c.width=Math.ceil(cssW*dmDpr);c.height=Math.ceil(cssH*dmDpr);
  g=c.getContext('2d');
  g.setTransform(dmDpr,0,0,dmDpr,0,0);
  g.font='500 '+fontSize+'px "Inter Variable","Noto Sans SC Variable","PingFang SC","Microsoft YaHei UI",sans-serif';
  g.textBaseline='top';
  g.shadowColor='rgba(0, 0, 0, 0.64)';
  g.shadowBlur=3;g.shadowOffsetY=1;
  g.fillStyle=item.colorHex;
  g.fillText(item.text,pad,pad);
  item.sprite=c;item.spriteKey=key;item.spritePad=pad;
  item.spriteCssW=cssW;item.spriteCssH=cssH;
  if(dmSpriteCacheSize>=160){dmSpriteCache={};dmSpriteCacheSize=0;}
  dmSpriteCache[cacheKey]={c:c,pad:pad,w:cssW,h:cssH};dmSpriteCacheSize++;
  return c;
};
DanmuEngine.prototype.paint=function(ctx,viewportWidth,viewportHeight,options){
  if(!this.active.length){
    if(!this.lastClearedEmpty){
      ctx.clearRect(0,0,viewportWidth,viewportHeight);
      this.lastClearedEmpty=true;
    }
    return;
  }
  this.lastClearedEmpty=false;
  ctx.clearRect(0,0,viewportWidth,viewportHeight);
  ctx.globalAlpha=Math.max(0.2,Math.min(1,options.opacity));
  ctx.textBaseline='top';
  ctx.shadowBlur=0;ctx.shadowOffsetY=0;
  dmSpriteBudget=4;
  for(var i=0;i<this.active.length;i++){
    var item=this.active[i];
    var y=Math.round(item.y);
    var sprite=this.spriteFor(item,options);
    if(sprite===undefined)continue; // 本帧 sprite 预算用完，下一帧再画
    if(sprite)ctx.drawImage(sprite,item.x-item.spritePad,y-item.spritePad,item.spriteCssW,item.spriteCssH);
    else{ctx.fillStyle=item.colorHex;ctx.fillText(item.text,item.x,y);}
  }
  ctx.globalAlpha=1;
};
DanmuEngine.prototype.setFont=function(ctx,options){
  var fontSize=displayFontSize(options.fontSize);
  // 不能只看缓存：canvas 改宽高会把 ctx.font 重置成默认 10px，
  // 缓存还以为是目标字号，measureText 测出偏小宽度，sprite 裁掉右边一半。
  var want='500 '+fontSize+'px "Inter Variable","Noto Sans SC Variable","PingFang SC","Microsoft YaHei UI",sans-serif';
  if(ctx.font!==want)ctx.font=want;
  ctx._dmFontSize=fontSize;
};
DanmuEngine.prototype.refreshOptions=function(ctx,viewportWidth,viewportHeight,options){
  if(viewportWidth<=0||viewportHeight<=0)return;
  this.setFont(ctx,options);
  var self=this;
  if(!this._measure)this._measure=function(text){return ctx.measureText(text).width;};
  this.arrange(viewportWidth,viewportHeight,options,this.lastVideoTime,0,this._measure);
  this.paint(ctx,viewportWidth,viewportHeight,options);
};
DanmuEngine.prototype.draw=function(ctx,videoTime,viewportWidth,viewportHeight,options){
  this.setFont(ctx,options);
  if(!this._measure)this._measure=function(t){return ctx.measureText(t).width;};
  this.step(videoTime,viewportWidth,viewportHeight,options,this._measure);
  this.paint(ctx,viewportWidth,viewportHeight,options);
};
// ===== 弹幕层驱动（移植自 PandaTv DanmuOverlay.tsx，MIT License）=====
var dmEngine=new DanmuEngine();
var dmRaf=0,dmWidth=0,dmHeight=0;
var dmSmoothTime=0,dmLastFrameAt=0,dmLastMediaTime=0,dmSmoothReady=false,dmLastRate=1,dmWaiting=false;
function dmResize(){
  var w=Math.floor(wrap.clientWidth),h=Math.floor(wrap.clientHeight);
  dmWidth=w;dmHeight=h;
  var dpr=Math.min(window.devicePixelRatio||1,1.5);dmDpr=dpr;dmOptionsDirty=true;
  var targetW=Math.round(w*dpr),targetH=Math.round(h*dpr);
  if(dmCanvas.width!==targetW||dmCanvas.height!==targetH){
    dmCanvas.width=targetW;dmCanvas.height=targetH;
  }
  dmCtx.setTransform(dpr,0,0,dpr,0,0);
  // resize 重置了 ctx 状态，旧的宽度测量/sprite 可能已裁切，全部失效重建
  dmEngine.widthCache={};dmEngine.widthCacheSize=0;dmEngine.cachedFontSize=null;
  dmSpriteCache={};dmSpriteCacheSize=0;
  for(var i=0;i<dmEngine.active.length;i++){dmEngine.active[i].sprite=null;dmEngine.active[i].spriteKey=null;}
  if(danmakuOn)dmEngine.refreshOptions(dmCtx,w,h,dmRenderOptions());
}
function dmFrameTime(now){
  var actual=v.currentTime||0;
  var rate=v.playbackRate||1;
  if(!dmSmoothReady||v.seeking){
    dmSmoothTime=actual;dmLastMediaTime=actual;dmSmoothReady=true;dmLastFrameAt=now;dmLastRate=rate;
    return dmSmoothTime;
  }
  if(!dmLastFrameAt){dmLastFrameAt=now;dmLastRate=rate;dmLastMediaTime=actual;return dmSmoothTime;}
  var elapsed=Math.min(0.1,Math.max(0,(now-dmLastFrameAt)/1000));
  dmLastFrameAt=now;dmLastMediaTime=actual;
  // 倍速切换（长按开始/松手）那一帧：跨切换的间隔不能按新速率整段推进，
  // 先把平滑时钟钳回真实时钟附近，避免松手瞬间弹幕窜动/回退触发引擎 reset
  if(rate!==dmLastRate){
    dmLastRate=rate;
    dmSmoothTime=Math.max(actual-0.3,Math.min(actual+0.1,dmSmoothTime));
    return dmSmoothTime;
  }
  // 用 rAF 时间推进，粗糙的媒体时钟更新不渗入运动；漂移按时间常数修正
  // （旧版每帧固定 4% 在 60/120Hz 下修正速度不一致，松手后弹幕忽快忽慢）
  var prev=dmSmoothTime;
  dmSmoothTime+=elapsed*rate;
  var drift=actual-dmSmoothTime;
  if(drift>0.35)dmSmoothTime=actual-0.05;        // 真落后太多才追赶，且不跳到真实时钟前面
  else dmSmoothTime+=drift*(1-Math.exp(-elapsed/0.6));
  // 单调不回退、领先真实时钟不超过 0.12 秒：回退会让引擎误判 seek 而清屏重发
  if(dmSmoothTime<prev)dmSmoothTime=prev;
  if(dmSmoothTime>actual+0.12)dmSmoothTime=Math.max(prev,actual+0.12);
  return dmSmoothTime;
}
function dmStopLoop(){
  if(dmRaf){cancelAnimationFrame(dmRaf);dmRaf=0;}
  dmSmoothReady=false;dmLastFrameAt=0;
}
var dmLastPaintAt=0;
function dmTick(now){
  dmRaf=0;
  if(!danmakuOn||document.hidden||v.paused||v.ended)return;
  if(now-dmLastPaintAt<15){dmRaf=requestAnimationFrame(dmTick);return;}
  dmLastPaintAt=now;
  // readyState<3（缓冲中）不能停循环：停了没人重启，弹幕就再也不出来
  // 缓冲中冻结最后一帧（不推进、不回退平滑时钟）；旧版 waiting 把平滑时钟
  // 重置到真实时钟，恢复时引擎误判跳变清屏重发，弹幕堆积掉帧
  if(!dmWaiting&&v.readyState>=2&&dmWidth>0&&dmHeight>0)
    dmEngine.draw(dmCtx,dmFrameTime(now),dmWidth,dmHeight,dmRenderOptions());
  else dmLastFrameAt=0;
  dmRaf=requestAnimationFrame(dmTick);
}
function dmStartLoop(){
  if(dmRaf||!danmakuOn||document.hidden||v.paused||v.ended)return;
  dmRaf=requestAnimationFrame(dmTick);
}
v.addEventListener('waiting',function(){dmWaiting=true;dmLastFrameAt=0;dmStartLoop();});
v.addEventListener('canplay',function(){dmWaiting=false;dmStartLoop();});
v.addEventListener('playing',function(){dmWaiting=false;dmStartLoop();});
v.addEventListener('pause',dmStopLoop);
v.addEventListener('ended',dmStopLoop);
v.addEventListener('seeked',function(){
  dmEngine.reset(v.currentTime||0);
  dmSmoothReady=false;dmLastFrameAt=0;
  if(dmWidth>0&&dmHeight>0){
    dmCtx.clearRect(0,0,dmWidth,dmHeight);
    if(!v.paused)dmStartLoop();
    else if(danmakuOn)dmEngine.refreshOptions(dmCtx,dmWidth,dmHeight,dmRenderOptions());
  }
});
document.addEventListener('visibilitychange',function(){
  if(document.hidden)dmStopLoop();else dmStartLoop();
});
if(window.ResizeObserver)new ResizeObserver(dmResize).observe(wrap);
window.addEventListener('resize',dmResize);
window.addEventListener('orientationchange',dmResize);
function dmSetEnabled(on){
  if(on){dmResize();dmStartLoop();}
  else{dmStopLoop();if(dmWidth>0)dmCtx.clearRect(0,0,dmWidth,dmHeight);}
}
function dmDispose(){
  dmStopLoop();
  dmEngine.dispose();
  if(dmWidth>0)dmCtx.clearRect(0,0,dmWidth,dmHeight);
}
window.__setDanmakuItems=function(rows){
  // 原生注入 [time,text,color,mode]，转成他的元组 [time,mode,color,text]
  var tuples=(rows||[]).map(function(r){
    var mode=(r[3]===4||r[3]===5)?r[3]:1;
    return [r[0],mode,r[2],r[1]];
  });
  dmEngine.setComments(tuples,v.currentTime||0);
  dmSmoothReady=false;dmLastFrameAt=0;
  dmResize();
  if(danmakuOn)dmStartLoop();
};
window.__setDanmakuSettings=function(s){
  if(!s)return;
  for(var k in s)dmSettings[k]=s[k];
  dmOptionsDirty=true;
  dmResize(); // refreshOptions 按新设置重排在屏弹幕（字号/区域/颜色/屏蔽词即时生效）
  dmStartLoop();
};
dmResize();
showControls();
</script></body></html>

"""##
}

// rebuild
