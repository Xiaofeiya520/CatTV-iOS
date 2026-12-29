import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer
import UIKit
import KSPlayer

// MARK: - 播放控制

final class PlayerController: NSObject, ObservableObject {
    @Published var isPlaying = false
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1.0
    @Published var danmakuOn = true
    @Published var danmakuItems: [DanmakuItem] = []
    @Published var danmakuStatus = ""
    @Published var errorText: String?
    @Published var isLoading = false
    @Published var subtitleOn = true
    @Published var subtitles: [SubtitleCue] = []
    var onFailure: ((String) -> Void)?
    var onEnded: (() -> Void)? // 播放完回调（自动下一集）
    var onProgress: ((Double, Double) -> Void)?
    private var failureFired = false
    private var endedFired = false
    private var triedWithoutReferer = false
    private var lastURLString = ""
    private var lastResumeAt: Double = 0
    private var watchdog: DispatchWorkItem?
    private var pollTimer: Timer?

    /// KSPlayer 内核视图（点播+直播共用，含原生手势/暂停/进度控件，暂停即时响应）
    let ksView: IOSVideoPlayerView = {
        KSOptions.secondPlayerType = KSMEPlayer.self // AVPlayer 播不了自动切 FFmpeg 内核
        let view = IOSVideoPlayerView()
        view.backgroundColor = .black
        return view
    }()

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        // 全屏返回后画面尺寸自恢复：ksView 始终填满父容器，避免黑屏只剩声音
        if let parent = ksView.superview, ksView.frame != parent.bounds, parent.bounds.width > 0 {
            ksView.frame = parent.bounds
            ksView.setNeedsLayout()
        }
        guard let layer = ksView.playerLayer else { return }
        let player = layer.player
        current = player.currentPlaybackTime.isFinite ? player.currentPlaybackTime : 0
        duration = player.duration.isFinite ? player.duration : 0
        isPlaying = layer.state.isPlaying
        if isPlaying && isLoading {
            isLoading = false
            errorText = nil
        }
        if layer.state == .playedToTheEnd, !endedFired {
            endedFired = true
            isPlaying = false
            onEnded?()
        } else if layer.state == .error, isLoading {
            fail("播放失败，线路无响应或格式不支持")
        }
    }

    func load(urlString: String, resumeAt: Double = 0) {
        load(urlString: urlString, resumeAt: resumeAt, useReferer: true)
    }

    private func load(urlString: String, resumeAt: Double, useReferer: Bool) {
        errorText = nil
        failureFired = false
        endedFired = false
        isLoading = true
        lastURLString = urlString
        lastResumeAt = resumeAt
        if useReferer { triedWithoutReferer = false }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else {
            fail("播放地址无效：\(trimmed.prefix(60))")
            return
        }
        let options = KSOptions()
        // 流畅优化：秒开起播、起播缓冲小、预缓冲大、拖动不精确 seek 更跟手
        options.isSecondOpen = true
        options.isAccurateSeek = false
        options.preferredForwardBufferDuration = 3
        options.maxBufferDuration = 60
        options.userAgent = Net.ua
        if useReferer, let host = url.host {
            options.appendHeader(["Referer": "https://\(host)/", "User-Agent": Net.ua])
        } else {
            options.appendHeader(["User-Agent": Net.ua])
        }
        if resumeAt > 5 { options.startPlayTime = resumeAt }
        options.startPlayRate = rate
        // 进度条跟播放同步：KSPlayer 时间回调直接驱动 current/duration，不靠轮询猜
        ksView.playTimeDidChange = { [weak self] currentTime, totalTime in
            guard let self = self else { return }
            // 节流 UI 刷新，避免进度回调太密拖卡画面；进度条仍跟得上
            if currentTime.isFinite, abs(currentTime - self.current) >= 0.25 { self.current = currentTime }
            if totalTime.isFinite, totalTime > 0, abs(totalTime - self.duration) >= 0.5 { self.duration = totalTime }
        }
        ksView.set(url: url, options: options)
        ksView.play() // 明确起播，不只依赖 isAutoPlay 默认值
        isPlaying = true
        setupRemoteCommands()
        // 看门狗：25 秒还没出画面且不在缓冲，判定失败触发自动换线路
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isLoading else { return }
            let state = self.ksView.playerLayer?.state
            if self.current <= 0, state != .buffering, state != .bufferFinished, state != .readyToPlay {
                self.fail("加载超时，线路无响应")
            } else if self.current <= 0 {
                // 还在缓冲，再等 15 秒
                let retry = DispatchWorkItem { [weak self] in
                    guard let self = self, self.isLoading, self.current <= 0 else { return }
                    self.fail("加载超时，线路无响应")
                }
                self.watchdog = retry
                DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: retry)
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func fail(_ message: String) {
        // 部分直播 CDN 带 Referer 反而无响应，去掉 Referer 重试一次再报失败换线路
        if !triedWithoutReferer, !lastURLString.isEmpty {
            triedWithoutReferer = true
            load(urlString: lastURLString, resumeAt: lastResumeAt, useReferer: false)
            return
        }
        isLoading = false
        errorText = message
        guard !failureFired else { return }
        failureFired = true
        onFailure?(message)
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
        center.playCommand.addTarget { [weak self] _ in self?.ksView.playerLayer?.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.ksView.playerLayer?.pause(); return .success }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.seek(by: 10); return .success }
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.seek(by: -10); return .success }
    }

    func toggle() {
        if isPlaying { ksView.pause(); isPlaying = false }
        else { ksView.play(); isPlaying = true }
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        ksView.playerLayer?.seek(time: target, autoPlay: true) { _ in }
        current = target
    }

    func seek(by delta: Double) { seek(to: current + delta) }

    func setRate(_ newRate: Float) {
        rate = newRate
        ksView.playerLayer?.player.playbackRate = newRate
    }

    func startPiP() {
        ksView.playerLayer?.isPipActive = true
    }

    func stop() {
        onProgress?(current, duration)
        ksView.playerLayer?.pause()
        isPlaying = false
    }

    func loadDanmaku(sources: [MediaSource], title: String, episode: String) {
        danmakuItems = []
        guard !sources.isEmpty else { danmakuStatus = "未添加弹幕源"; return }
        danmakuStatus = "弹幕加载中…"
        Task {
            for source in sources {
                let items = await DanmakuService.fetch(base: source.url, title: title, episode: episode)
                if !items.isEmpty {
                    await MainActor.run {
                        self.danmakuItems = items
                        self.danmakuStatus = "弹幕 \(items.count) 条"
                    }
                    return
                }
            }
            await MainActor.run { self.danmakuStatus = "未找到弹幕" }
        }
    }
}


// MARK: - 视频层 + 投屏按钮

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.activeTintColor = .white
        view.tintColor = .white
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 弹幕层

struct DanmakuOverlay: View {
    @ObservedObject var controller: PlayerController
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if controller.danmakuOn {
                    ForEach(visibleItems, id: \.id) { item in
                        Text(item.text)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(color(item.color))
                            .shadow(color: .black, radius: 1, x: 1, y: 1)
                            .lineLimit(1)
                            .fixedSize()
                            .offset(x: xOffset(item, width: geo.size.width),
                                    y: laneY(item, height: geo.size.height))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .clipped()
    }

    private var visibleItems: [DanmakuItem] {
        let now = controller.current
        return Array(controller.danmakuItems.filter { $0.time <= now && now - $0.time < 8 }.suffix(40))
    }

    private func xOffset(_ item: DanmakuItem, width: CGFloat) -> CGFloat {
        if item.mode == 4 || item.mode == 5 {
            return max(0, (width - 200) / 2)
        }
        let progress = (controller.current - item.time) / 8.0
        return width - CGFloat(progress) * (width + 260)
    }

    private func laneY(_ item: DanmakuItem, height: CGFloat) -> CGFloat {
        let lanes = max(4, Int(height / 34) - 2)
        let lane = abs(item.text.hashValue) % lanes
        if item.mode == 4 { return height - CGFloat(lane + 1) * 30 }
        return 12 + CGFloat(lane) * 26
    }

    private func color(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - 播放画面 + 控件 + 手势

/// 承载 KSPlayer 视图的容器：ksView 只被挂进当前容器，
/// 全屏退出后内嵌容器重新挂载它，避免画面黑屏只剩声音
final class KSContainerView: UIView {
    weak var hosted: UIView?
    override func layoutSubviews() {
        super.layoutSubviews()
        hosted?.frame = bounds
    }
}

struct KSPlayerSurfaceView: UIViewRepresentable {
    var controller: PlayerController
    var onBack: (() -> Void)? = nil
    func makeUIView(context: Context) -> KSContainerView {
        let container = KSContainerView()
        container.backgroundColor = .black
        attach(to: container)
        return container
    }
    func updateUIView(_ container: KSContainerView, context: Context) {
        attach(to: container)
    }
    private func attach(to container: KSContainerView) {
        let ksView = controller.ksView
        ksView.backBlock = onBack
        ksView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if ksView.superview !== container {
            ksView.removeFromSuperview()
            container.addSubview(ksView)
        }
        container.hosted = ksView
        ksView.frame = container.bounds
        ksView.setNeedsLayout()
        ksView.layoutIfNeeded()
    }
    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: KSContainerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 180)
    }
}

/// 播放器内可选取的播放源（同一部影片在不同源的条目）
struct PlayerSourceOption: Identifiable {
    var source: MediaSource
    var item: VodItem
    var lineCount: Int
    var episodeCount: Int
    var id: String { source.url + "|" + item.id }
}

struct PlayerSurface: View {
    @ObservedObject var controller: PlayerController
    var title: String
    var lineNames: [String] = []
    var lineLabels: [String: String] = [:]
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
    @State private var showSourceDrawer = false

    var body: some View {
        ZStack {
            Color.black
            KSPlayerSurfaceView(controller: controller, onBack: onBack)
            DanmakuOverlay(controller: controller)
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
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(error).font(.caption).foregroundColor(.white)
                        .multilineTextAlignment(.center)
                }
                .padding(16).background(Color.black.opacity(0.65)).cornerRadius(12)
                .padding(.horizontal, 30)
                .allowsHitTesting(false)
            }
            // Panda 式布局（独立实现）：左上返回+片名集数、右上投屏、
            // 底部原生进度/暂停/时间、右下倍速/线路/弹幕/全屏、右侧线路抽屉
            VStack {
                HStack(alignment: .center, spacing: 10) {
                    // 只留 KSPlayer 自带的一个返回按钮，这里不再叠加第二个
                    Text(title).font(.subheadline).foregroundColor(.white)
                        .lineLimit(1).truncationMode(.tail)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.black.opacity(0.35)).cornerRadius(14)
                        .layoutPriority(1)
                        .padding(.leading, onBack == nil ? 0 : 52)
                    Spacer(minLength: 8)
                    RoutePicker()
                        .frame(width: 38, height: 38)
                        .background(Color.black.opacity(0.35)).cornerRadius(19)
                    Button { controller.startPiP() } label: {
                        Image(systemName: "pip.enter")
                            .foregroundColor(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.black.opacity(0.35)).cornerRadius(19)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                HStack(spacing: 8) {
                    Spacer()
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { r in
                            Button("\(r, specifier: "%.2g")x 倍速") { controller.setRate(Float(r)) }
                        }
                    } label: {
                        Text(String(format: "%.2gx", controller.rate))
                            .font(.caption).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.black.opacity(0.5)).cornerRadius(16)
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer.toggle() }
                    } label: {
                        Label("线路", systemImage: "list.bullet.rectangle")
                            .font(.caption).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.black.opacity(0.5)).cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                    Button { controller.danmakuOn.toggle() } label: {
                        Text(controller.danmakuOn ? "弹幕开" : "弹幕关")
                            .font(.caption).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.black.opacity(0.5)).cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                    if onFullscreen != nil {
                        Button { onFullscreen?() } label: {
                            Image(systemName: isFullscreen
                                  ? "arrow.down.right.and.arrow.up.left"
                                  : "arrow.up.left.and.arrow.down.right")
                                .font(.caption).foregroundColor(.white)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Color.black.opacity(0.5)).cornerRadius(16)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 58)
            }
            .padding(12)
            if showSourceDrawer {
                sourceDrawer
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showSourceDrawer)
    }

    /// 右侧线路抽屉：自动选择 + 各源线路列表，点选切换源播同一集
    private var sourceDrawer: some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.25)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("播放线路").font(.headline).foregroundColor(.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            onAutoSource?()
                            withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "wand.and.stars")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("自动选择").font(.subheadline)
                                    Text("测速后选最快的可播源").font(.caption2).opacity(0.7)
                                }
                                Spacer()
                                if autoSource { Image(systemName: "checkmark") }
                            }
                            .foregroundColor(.white)
                            .padding(12)
                            .background(autoSource ? Theme.accent.opacity(0.35) : Color.white.opacity(0.10))
                            .cornerRadius(12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if loadingSources {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white)
                                Text("正在查找可播源…").font(.caption).foregroundColor(.white.opacity(0.8))
                            }
                            .padding(.vertical, 6)
                        }
                        ForEach(sourceOptions) { option in
                            let isCurrent = option.source.url == currentSourceURL
                            Button {
                                onSelectSource?(option)
                                withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isCurrent ? "play.circle.fill" : "server.rack")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.source.name).font(.subheadline).lineLimit(1)
                                        Text("\(option.lineCount) 条线路 · \(option.episodeCount) 集")
                                            .font(.caption2).opacity(0.7)
                                    }
                                    Spacer()
                                    if isCurrent && !autoSource { Image(systemName: "checkmark") }
                                }
                                .foregroundColor(.white)
                                .padding(12)
                                .background(isCurrent ? Theme.accent.opacity(0.35) : Color.white.opacity(0.10))
                                .cornerRadius(12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if !lineNames.isEmpty {
                            Text("当前源线路").font(.subheadline.bold()).foregroundColor(.white)
                                .padding(.top, 8)
                            ForEach(Array(lineNames.enumerated()), id: \.offset) { index, name in
                                Button {
                                    onSelectLine?(index)
                                    withAnimation(.easeInOut(duration: 0.22)) { showSourceDrawer = false }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(name).font(.subheadline).lineLimit(1)
                                        if let label = lineLabels[name] {
                                            Text(label).font(.caption2).opacity(0.8)
                                        }
                                        Spacer()
                                        if index == selectedLine { Image(systemName: "checkmark") }
                                    }
                                    .foregroundColor(.white)
                                    .padding(12)
                                    .background(index == selectedLine ? Theme.accent.opacity(0.35) : Color.white.opacity(0.10))
                                    .cornerRadius(12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 20)
                }
            }
            .frame(width: 320)
            .background(.ultraThinMaterial)
            .background(Color.black.opacity(0.72))
        }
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

struct PlayPageView: View {
    var item: VodItem
    var source: MediaSource?
    var initialEpisodeURL: String? = nil
    var initialEpisodeName: String = ""

    @EnvironmentObject var store: SourceStore
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var favorites: FavoriteStore
    @Environment(\.horizontalSizeClass) var sizeClass
    @Environment(\.presentationMode) var presentationMode

    @StateObject private var controller = PlayerController()
    @State private var detail: VodItem?
    @State private var groupIndex = 0
    @State private var episodeIndex = 0
    @State private var lineLabels: [String: String] = [:]
    @State private var related: [VodItem] = []
    @State private var expandedIntro = false
    @State private var episodePage = 0
    @State private var fullscreen = false
    @State private var started = false
    @State private var triedGroups: Set<Int> = []
    @State private var speedLabels: [String: String] = [:]
    @State private var toolMessage: String?
    @State private var subtitleURL = ""
    @State private var sourceOptions: [PlayerSourceOption] = []
    @State private var activeSource: MediaSource?
    @State private var autoSource = true
    @State private var loadingSourceOptions = false
    @State private var triedSourceURLs: Set<String> = []
    @EnvironmentObject var localLibrary: LocalLibrary

    private var shown: VodItem { detail ?? item }
    private var effectiveSource: MediaSource? { activeSource ?? source }
    private var groups: [PlayGroup] { CMSService.playGroups(from: shown) }
    private var currentGroup: PlayGroup? {
        groups.indices.contains(groupIndex) ? groups[groupIndex] : groups.first
    }
    private var currentEpisode: Episode? {
        guard let group = currentGroup else { return nil }
        return group.episodes.indices.contains(episodeIndex) ? group.episodes[episodeIndex] : group.episodes.first
    }
    private var favoriteID: String { (source?.url ?? shown.sourceURL) + "|" + shown.id }

    var body: some View {
        Group {
            if sizeClass == .regular {
                HStack(alignment: .top, spacing: 14) {
                    playerArea
                        .frame(maxWidth: .infinity)
                    detailPanel
                        .frame(width: 360)
                }
                .padding(14)
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        playerArea
                        detailPanel
                    }
                    .padding(12)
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
        .task { await setup() }
        .onAppear {
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: true)
        }
        .onDisappear {
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: false)
            controller.onProgress = nil
            controller.stop()
            saveProgress()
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
            title: "\(shown.name) \(currentEpisode?.name ?? "")",
            lineNames: groups.map { $0.name },
            lineLabels: lineLabels,
            selectedLine: groupIndex,
            onSelectLine: { index in selectGroup(index) },
            onBack: { if isFullscreen { fullscreen = false } else { presentationMode.wrappedValue.dismiss() } },
            onFullscreen: { fullscreen.toggle() },
            isFullscreen: isFullscreen,
            sourceOptions: sourceOptions,
            currentSourceURL: effectiveSource?.url ?? shown.sourceURL,
            autoSource: autoSource,
            loadingSources: loadingSourceOptions,
            onSelectSource: { option in switchSource(option) },
            onAutoSource: { Task { await autoSelectSource() } })
    }

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Text(shown.name).font(.title3.bold()).foregroundColor(.white)
                    Spacer()
                    Button {
                        favorites.toggle(FavoriteItem(
                            id: favoriteID, vodID: shown.id, name: shown.name, pic: shown.pic,
                            remarks: shown.remarks, year: shown.year, typeName: shown.typeName,
                            sourceName: source?.name ?? shown.sourceName,
                            sourceURL: source?.url ?? shown.sourceURL, addedAt: Date()))
                    } label: {
                        Label(favorites.contains(id: favoriteID) ? "已收藏" : "收藏",
                              systemImage: favorites.contains(id: favoriteID) ? "bookmark.fill" : "bookmark")
                            .font(.caption)
                            .foregroundColor(favorites.contains(id: favoriteID) ? Theme.accent : .white)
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
                toolsSection
                if !controller.danmakuStatus.isEmpty {
                    Text(controller.danmakuStatus).font(.caption2).foregroundColor(Theme.secondary)
                }
            }
            .padding(16)
        }
        .background(.ultraThinMaterial)
        .cornerRadius(14)
    }


    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("工具").font(.headline).foregroundColor(.white)
            if let msg = toolMessage {
                Text(msg).font(.caption).foregroundColor(.orange)
            }
            HStack(spacing: 8) {
                toolButton("下载", "arrow.down.circle") {
                    if let ep = currentEpisode {
                        localLibrary.download(name: "\(shown.name) \(ep.name)", urlString: ep.url)
                        toolMessage = "已开始下载，到「我的→本地下载」看进度"
                    }
                }
                toolButton(controller.subtitleOn ? "字幕开" : "字幕关", "captions.bubble") {
                    controller.subtitleOn.toggle()
                }
            }
            HStack(spacing: 8) {
                TextField("字幕地址 srt/ass/vtt", text: $subtitleURL)
                    .autocapitalization(.none).disableAutocorrection(true)
                    .font(.caption).foregroundColor(.white)
                    .padding(8).background(.thinMaterial).cornerRadius(8)
                Button("加载字幕") {
                    controller.loadSubtitle(urlString: subtitleURL)
                    toolMessage = "字幕加载中…"
                }.font(.caption).foregroundColor(Theme.accent)
            }
            if !controller.subtitles.isEmpty {
                Text("字幕 \(controller.subtitles.count) 条").font(.caption2).foregroundColor(Theme.secondary)
            }
        }
    }

    private func toolButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.caption)
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(.thinMaterial).cornerRadius(9)
        }
        .buttonStyle(.plain)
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
                Text("选集").font(.headline).foregroundColor(.white)
                Text("\(group.episodes.count)集").font(.caption).foregroundColor(Theme.secondary)
                if let label = lineLabels[group.name] {
                    Text(label).font(.caption2.bold()).foregroundColor(Theme.accent)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.16)).cornerRadius(5)
                }
                Spacer()
                if pageCount > 1 {
                    ForEach(0..<pageCount, id: \.self) { p in
                        Button("\(p * pageSize + 1)-\(min((p + 1) * pageSize, group.episodes.count))") {
                            episodePage = p
                        }
                        .font(.caption)
                        .foregroundColor(p == page ? .black : Theme.secondary)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(p == page ? Theme.accent : Theme.cardLight)
                        .cornerRadius(12)
                    }
                }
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
                                    if let label = lineLabels[g.name] {
                                        Text(label).font(.caption2.bold())
                                    }
                                }
                                .foregroundColor(index == groupIndex ? .black : .white)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(index == groupIndex ? Theme.accent : Theme.cardLight)
                                .cornerRadius(9)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(Array(slice.enumerated()), id: \.element.id) { offset, ep in
                    let index = start + offset
                    Button {
                        selectEpisode(index)
                    } label: {
                        Text(episodeShortName(ep.name, index: index))
                            .font(.subheadline).lineLimit(1)
                            .foregroundColor(index == episodeIndex ? .black : .white)
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .background(index == episodeIndex ? Theme.accent : Theme.cardLight)
                            .cornerRadius(9)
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
            Text("演职员").font(.headline).foregroundColor(.white)
            let names = (shown.director + "," + shown.actor)
                .components(separatedBy: CharacterSet(charactersIn: ",，/、"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 12) {
                ForEach(Array(names.prefix(8).enumerated()), id: \.offset) { _, name in
                    VStack(spacing: 5) {
                        ZStack {
                            Circle().fill(Theme.cardLight).frame(width: 52, height: 52)
                            Text(String(name.prefix(1))).foregroundColor(.white).font(.headline)
                        }
                        Text(name).font(.caption).foregroundColor(.white).lineLimit(1)
                    }
                }
            }
        }
    }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("相关推荐").font(.headline).foregroundColor(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(related.prefix(10)) { rel in
                        NavigationLink(destination: PlayPageView(item: rel, source: source)) {
                            VodCell(item: rel).frame(width: 110, alignment: .leading).clipped()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func setup() async {
        if groups.isEmpty, let source = effectiveSource {
            detail = try? await CMSService.fetchDetail(base: source.url, id: item.id)
        }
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
            let digits = initialEpisodeName.filter { $0.isNumber }
            outer2: for (gi, group) in groups.enumerated() {
                for (ei, ep) in group.episodes.enumerated()
                where ep.name == initialEpisodeName ||
                      (!digits.isEmpty && ep.name.filter { $0.isNumber } == digits) {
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
                    groupIndex = fastest
                    episodeIndex = min(episodeIndex, max(0, groups[fastest].episodes.count - 1))
                }
            }
            playCurrent(resume: true)
        }
        probeAllLines()
        loadRelated()
        Task { await loadSourceOptions() }
    }

    /// 在已选取的源里找同一部影片，生成播放器内可切换的源列表
    private func loadSourceOptions() async {
        guard !loadingSourceOptions else { return }
        loadingSourceOptions = true
        let title = shown.name
        var sources = store.selectedCMSSources
        if let current = effectiveSource, !sources.contains(where: { $0.url == current.url }) {
            sources.append(current)
        }
        let options: [PlayerSourceOption] = await withTaskGroup(of: PlayerSourceOption?.self) { group in
            for src in sources {
                group.addTask {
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
            }
            var collected: [PlayerSourceOption] = []
            for await option in group {
                if let option = option { collected.append(option) }
            }
            return collected
        }
        let currentURL = effectiveSource?.url ?? ""
        sourceOptions = options.sorted {
            if ($0.source.url == currentURL) != ($1.source.url == currentURL) {
                return $0.source.url == currentURL
            }
            return $0.episodeCount > $1.episodeCount
        }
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
        let episodeName = currentEpisode?.name ?? ""
        let episodeDigits = episodeName.filter { $0.isNumber }
        let oldIndex = episodeIndex
        detail = option.item
        activeSource = option.source
        autoSource = false
        triedGroups = []
        lineLabels = [:]
        // 在新源里定位同一集：集名/集数优先，其次同序号
        var locatedGroup = 0
        var locatedEpisode = min(oldIndex, max(0, (groups.first?.episodes.count ?? 1) - 1))
        outer: for (gi, group) in groups.enumerated() {
            for (ei, ep) in group.episodes.enumerated()
            where ep.name == episodeName ||
                  (!episodeDigits.isEmpty && ep.name.filter { $0.isNumber } == episodeDigits) {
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

    /// 自动选择：测速各可播源同一集，选最快的切换
    private func autoSelectSource() async {
        autoSource = true
        if sourceOptions.isEmpty { await loadSourceOptions() }
        guard sourceOptions.count > 1 else {
            toolMessage = "只有一个可播源"
            return
        }
        let episodeName = currentEpisode?.name ?? ""
        let episodeDigits = episodeName.filter { $0.isNumber }
        let candidates = sourceOptions
        let fastest: PlayerSourceOption? = await withTaskGroup(of: (PlayerSourceOption, Int)?.self) { group in
            for option in candidates {
                group.addTask {
                    let groups = CMSService.playGroups(from: option.item)
                    var url: String?
                    for g in groups {
                        if let ep = g.episodes.first(where: {
                            $0.name == episodeName ||
                            (!episodeDigits.isEmpty && $0.name.filter { $0.isNumber } == episodeDigits)
                        }) { url = ep.url; break }
                    }
                    if url == nil { url = groups.first?.episodes.first?.url }
                    guard let target = url, let ms = await Net.speedMs(urlString: target) else { return nil }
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
        if let fastest = fastest {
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

    private func playCurrent(resume: Bool, resumeAtOverride: Double? = nil) {
        guard let ep = currentEpisode else { return }
        var resumeAt: Double = resumeAtOverride ?? 0
        let recordID = (effectiveSource?.url ?? shown.sourceURL) + "|" + shown.id + "|" + ep.url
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
            } else if autoSource,
                      let nextOption = sourceOptions.first(where: {
                          $0.source.url != (effectiveSource?.url ?? shown.sourceURL) &&
                          !triedSourceURLs.contains($0.source.url)
                      }) {
                triedSourceURLs.insert(effectiveSource?.url ?? shown.sourceURL)
                toolMessage = "\(message)，自动切换源：\(nextOption.source.name)"
                switchSource(nextOption)
                autoSource = true
            } else {
                toolMessage = message + "（所有线路都试过了）"
            }
        }
        controller.onEnded = { [self] in
            // 自动下一集（设置→播放→自动连播，默认开）
            let autoNext = UserDefaults.standard.object(forKey: "cattv.playback.autoNext") as? Bool ?? true
            guard autoNext, let group = currentGroup,
                  episodeIndex + 1 < group.episodes.count else { return }
            toolMessage = "自动播放下一集"
            selectEpisode(episodeIndex + 1)
        }
        controller.load(urlString: ep.url, resumeAt: resumeAt)
        let activity = NSUserActivity(activityType: "app.cattv.ios.continueWatching")
        activity.title = "继续看 \(shown.name)"
        activity.isEligibleForSearch = true
        activity.isEligibleForPrediction = true
        activity.becomeCurrent()
        controller.updateNowPlaying(title: "\(shown.name) \(ep.name)")
        controller.loadDanmaku(sources: store.danmakuSources, title: shown.name, episode: ep.name)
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
        let recordID = (effectiveSource?.url ?? shown.sourceURL) + "|" + shown.id + "|" + ep.url
        if controller.current > 0 {
            history.updateProgress(id: recordID, position: controller.current, duration: controller.duration)
        }
    }

    private func selectGroup(_ index: Int) {
        guard groups.indices.contains(index), index != groupIndex else { return }
        saveProgress()
        groupIndex = index
        episodeIndex = min(episodeIndex, max(0, groups[index].episodes.count - 1))
        episodePage = episodeIndex / 20
        playCurrent(resume: false)
    }

    private func selectEpisode(_ index: Int) {
        guard index != episodeIndex else { return }
        saveProgress()
        episodeIndex = index
        playCurrent(resume: true)
    }

    /// 所有线路并行探测分辨率（取每条线路第一集 m3u8 清单）
    private func probeAllLines() {
        for group in groups {
            guard let first = group.episodes.first, lineLabels[group.name] == nil else { continue }
            let name = group.name
            Task {
                async let label = ResolutionProbe.probe(urlString: first.url)
                async let ms = Net.speedMs(urlString: first.url)
                let (l, m) = await (label, ms)
                await MainActor.run {
                    var parts: [String] = []
                    if let l = l { parts.append(l) }
                    if let m = m { parts.append("\(m)ms") }
                    if !parts.isEmpty { lineLabels[name] = parts.joined(separator: " ") }
                    if let m = m { speedLabels[name] = "\(m)ms" }
                }
            }
        }
    }

    private func loadRelated() {
        guard let source = source else { return }
        Task {
            if let page = try? await CMSService.fetch(base: source.url, page: 1, categoryID: nil, keyword: nil) {
                await MainActor.run {
                    related = page.items.filter { $0.id != shown.id }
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
                    onBack: { presentationMode.wrappedValue.dismiss() },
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
            NotificationCenter.default.post(name: Notification.Name("cattv.playerPresented"), object: false)
            controller.onProgress = nil
            controller.stop()
            if let record = record, controller.current > 0 {
                history.updateProgress(id: record.id, position: controller.current, duration: controller.duration)
            }
        }
    }
}
