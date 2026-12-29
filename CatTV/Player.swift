import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer
import UIKit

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
    private var failureFired = false
    private var loadStartedAt = Date()
    private var watchdog: DispatchWorkItem?

    let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    weak var playerLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    var onProgress: ((Double, Double) -> Void)?

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self = self else { return }
            self.current = time.seconds.isFinite ? time.seconds : 0
            let d = self.player.currentItem?.duration.seconds ?? 0
            self.duration = d.isFinite ? d : 0
            self.isPlaying = self.player.rate > 0
        }
    }

    func load(urlString: String, resumeAt: Double = 0) {
        errorText = nil
        failureFired = false
        isLoading = true
        loadStartedAt = Date()
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") else {
            fail("播放地址无效：\(trimmed.prefix(60))")
            return
        }
        // 带浏览器请求头，很多 CDN 不带 Referer/UA 会 403
        var headers = ["User-Agent": Net.ua]
        if let host = url.host { headers["Referer"] = "https://\(host)/" }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        statusObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if observed.status == .readyToPlay {
                    self.isLoading = false
                    self.errorText = nil
                } else if observed.status == .failed {
                    let reason = observed.error?.localizedDescription ?? "未知错误"
                    self.fail("播放失败：\(reason)")
                }
            }
        }
        NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                               object: item, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.fail("播放中断：\(err?.localizedDescription ?? "网络错误")")
        }
        player.replaceCurrentItem(with: item)
        player.automaticallyWaitsToMinimizeStalling = true
        if resumeAt > 5 {
            player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
        }
        player.rate = rate
        player.play()
        isPlaying = true
        setupRemoteCommands()
        // 看门狗：15 秒还没出画面且时长为 0，判定失败触发自动换线路
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isLoading else { return }
            if self.duration <= 0 && self.current <= 0 {
                self.fail("加载超时，线路无响应")
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func fail(_ message: String) {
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
        center.playCommand.addTarget { [weak self] _ in self?.player.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.player.pause(); return .success }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.seek(by: 10); return .success }
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.seek(by: -10); return .success }
    }

    func toggle() {
        if player.rate > 0 { player.pause(); isPlaying = false }
        else { player.rate = rate; player.play(); isPlaying = true }
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        current = target
    }

    func seek(by delta: Double) { seek(to: current + delta) }

    func setRate(_ newRate: Float) {
        rate = newRate
        if player.rate > 0 { player.rate = newRate }
    }

    func startPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let layer = playerLayer else { return }
        if pipController == nil {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
        }
        pipController?.startPictureInPicture()
    }

    func stop() {
        onProgress?(current, duration)
        player.pause()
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

extension PlayerController: AVPictureInPictureControllerDelegate {}

// MARK: - 视频层 + 投屏按钮

struct VideoLayerView: UIViewRepresentable {
    var controller: PlayerController
    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.playerLayer.player = controller.player
        view.playerLayer.videoGravity = .resizeAspect
        controller.playerLayer = view.playerLayer
        return view
    }
    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== controller.player {
            uiView.playerLayer.player = controller.player
        }
        controller.playerLayer = uiView.playerLayer
    }
}

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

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

    @State private var showControls = true
    @State private var hideTask: DispatchWorkItem?
    @State private var seekHint: String?
    @State private var dragStart: CGPoint?
    @State private var dragBaseTime: Double = 0
    @State private var savedRate: Float = 1.0
    @State private var longPressing = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                VideoLayerView(controller: controller)
                DanmakuOverlay(controller: controller)
                VStack {
                    Spacer()
                    if let sub = controller.currentSubtitle {
                        Text(sub).font(.system(size: 17, weight: .medium)).foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Color.black.opacity(0.55)).cornerRadius(8)
                            .padding(.bottom, 64).padding(.horizontal, 20)
                    }
                }
                .allowsHitTesting(false)
                if controller.isLoading {
                    VStack(spacing: 10) {
                        ProgressView().progressViewStyle(.circular).tint(.white)
                        Text("加载中…").font(.caption).foregroundColor(.white)
                    }
                    .padding(18).background(Color.black.opacity(0.55)).cornerRadius(12)
                }
                if let error = controller.errorText, !controller.isLoading {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text(error).font(.caption).foregroundColor(.white)
                            .multilineTextAlignment(.center)
                    }
                    .padding(16).background(Color.black.opacity(0.65)).cornerRadius(12)
                    .padding(.horizontal, 30)
                }
                gestureLayer(size: geo.size)
                if let hint = seekHint {
                    Text(hint)
                        .font(.headline).foregroundColor(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Color.black.opacity(0.6)).cornerRadius(10)
                }
                if showControls {
                    controls
                }
            }
        }
        .onAppear { scheduleHide() }
    }

    private func gestureLayer(size: CGSize) -> some View {
        GestureOverlay(
            onSingleTap: {
                showControls.toggle()
                if showControls { scheduleHide() }
            },
            onDoubleTap: { location in
                if location.x < size.width / 2 {
                    controller.seek(by: -10); flashHint("-10秒")
                } else {
                    controller.seek(by: 10); flashHint("+10秒")
                }
            },
            onLongPress: { pressing in
                if pressing {
                    savedRate = controller.rate
                    controller.setRate(2.0)
                    longPressing = true
                    seekHint = "2.0x 倍速"
                } else if longPressing {
                    controller.setRate(savedRate)
                    longPressing = false
                    seekHint = nil
                }
            },
            onPan: { translation, startLocation, ended in
                if dragStart == nil {
                    dragStart = startLocation
                    dragBaseTime = controller.current
                }
                let dx = translation.width
                let dy = translation.height
                if abs(dx) > abs(dy) {
                    let delta = Double(dx / max(size.width, 1)) * 120
                    seekHint = "\(delta >= 0 ? "+" : "")\(Int(delta))秒  \(timeText(dragBaseTime + delta))"
                    if ended { controller.seek(to: dragBaseTime + delta) }
                } else if startLocation.x < size.width / 2 {
                    UIScreen.main.brightness = min(1, max(0, UIScreen.main.brightness + CGFloat(-dy) * 0.0015))
                    seekHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                } else {
                    controller.player.volume = min(1, max(0, controller.player.volume + Float(-dy) * 0.0015))
                    seekHint = "音量 \(Int(controller.player.volume * 100))%"
                }
                if ended {
                    dragStart = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
                }
            })
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let onBack = onBack {
                    Button { onBack() } label: {
                        Image(systemName: "chevron.left").font(.headline)
                    }
                }
                Text(title).font(.subheadline).lineLimit(1)
                Spacer()
                RoutePicker().frame(width: 34, height: 30)
                Text("投屏").font(.caption)
                Button { controller.startPiP() } label: {
                    Image(systemName: "pip.enter").font(.headline)
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(LinearGradient(colors: [.black.opacity(0.65), .clear],
                                       startPoint: .top, endPoint: .bottom))
            Spacer()
            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { controller.duration > 0 ? controller.current / controller.duration : 0 },
                        set: { controller.seek(to: $0 * controller.duration) }),
                    in: 0...1)
                    .accentColor(Theme.accent)
                HStack(spacing: 18) {
                    Button { controller.toggle() } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                    }
                    Text("\(timeText(controller.current)) / \(timeText(controller.duration))")
                        .font(.caption).monospacedDigit()
                    Spacer()
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { r in
                            Button("\(r, specifier: "%.2g")x") { controller.setRate(Float(r)) }
                        }
                    } label: {
                        Text(controller.rate == 1 ? "倍速" : "\(controller.rate, specifier: "%.2g")x")
                            .font(.caption)
                    }
                    if !lineNames.isEmpty {
                        Menu {
                            ForEach(Array(lineNames.enumerated()), id: \.offset) { index, name in
                                Button {
                                    onSelectLine?(index)
                                } label: {
                                    HStack {
                                        Text(name)
                                        if let label = lineLabels[name] { Text(label) }
                                        if index == selectedLine { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        } label: {
                            Text("线路").font(.caption)
                        }
                    }
                    Button {
                        controller.danmakuOn.toggle()
                        flashHint(controller.danmakuOn ? "弹幕开" : "弹幕关")
                    } label: {
                        Text("弹幕").font(.caption)
                            .foregroundColor(controller.danmakuOn ? Theme.accent : .white)
                    }
                    Button {
                        onFullscreen?()
                    } label: {
                        Image(systemName: isFullscreen
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.headline)
                    }
                }
                .foregroundColor(.white)
            }
            .padding(.horizontal, 14).padding(.bottom, 10).padding(.top, 16)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.7)],
                                       startPoint: .top, endPoint: .bottom))
        }
    }

    private func flashHint(_ text: String) {
        seekHint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if seekHint == text { seekHint = nil }
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let task = DispatchWorkItem { showControls = false }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: task)
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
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
    @State private var quoteKeyword = ""
    @State private var quoteHits: [QuoteHit] = []
    @State private var subtitleURL = ""
    @State private var shareItems: [Any] = []
    @State private var showingShare = false
    @EnvironmentObject var localLibrary: LocalLibrary

    private var shown: VodItem { detail ?? item }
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
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarHidden(true)
        .fullScreenCover(isPresented: $fullscreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                surface(isFullscreen: true)
            }
            .preferredColorScheme(.dark)
        }
        .task { await setup() }
        .onDisappear {
            controller.onProgress = nil
            controller.stop()
            saveProgress()
        }
    }

    private var playerArea: some View {
        surface(isFullscreen: false)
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
            isFullscreen: isFullscreen)
    }

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Text(shown.name).font(.title3).bold().foregroundColor(.white)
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
                            .background(Theme.cardLight).cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    if !shown.score.isEmpty && shown.score != "0" && shown.score != "0.0" {
                        Text(shown.score).foregroundColor(Theme.score).bold()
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
        .background(Theme.card)
        .cornerRadius(14)
    }


    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("工具").font(.headline).foregroundColor(.white)
            if let msg = toolMessage {
                Text(msg).font(.caption).foregroundColor(.orange)
            }
            HStack(spacing: 8) {
                toolButton("截图", "camera") {
                    Task {
                        if let image = await CaptureService.snapshot(player: controller.player, at: controller.current) {
                            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                            shareItems = [image]; showingShare = true
                            toolMessage = "截图已保存到相册"
                        } else { toolMessage = "截图失败" }
                    }
                }
                toolButton("GIF", "photo.on.rectangle") {
                    Task {
                        toolMessage = "GIF 生成中…"
                        if let url = await CaptureService.makeGIF(player: controller.player, from: controller.current) {
                            shareItems = [url]; showingShare = true
                            toolMessage = "GIF 已生成"
                        } else { toolMessage = "GIF 生成失败" }
                    }
                }
                toolButton("下载", "arrow.down.circle") {
                    if let ep = currentEpisode {
                        localLibrary.download(name: "\(shown.name) \(ep.name)", urlString: ep.url)
                        toolMessage = "已开始下载，到设置→本地/下载查看"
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
                    .padding(8).background(Theme.cardLight).cornerRadius(8)
                Button("加载字幕") {
                    controller.loadSubtitle(urlString: subtitleURL)
                    toolMessage = "字幕加载中…"
                }.font(.caption).foregroundColor(Theme.accent)
            }
            if !controller.subtitles.isEmpty {
                Text("字幕 \(controller.subtitles.count) 条").font(.caption2).foregroundColor(Theme.secondary)
            }
            HStack(spacing: 8) {
                TextField("台词搜索：输入一句台词", text: $quoteKeyword)
                    .font(.caption).foregroundColor(.white)
                    .padding(8).background(Theme.cardLight).cornerRadius(8)
                Button("搜台词") {
                    quoteHits = QuoteSearch.search(keyword: quoteKeyword,
                                                   subtitles: controller.subtitles,
                                                   danmaku: controller.danmakuItems)
                    toolMessage = quoteHits.isEmpty ? "没找到（需先加载字幕或弹幕）" : "找到 \(quoteHits.count) 处"
                }.font(.caption).foregroundColor(Theme.accent)
            }
            ForEach(quoteHits.prefix(10)) { hit in
                Button {
                    controller.seek(to: hit.time)
                } label: {
                    HStack(spacing: 8) {
                        Text(timeLabel(hit.time)).font(.caption).monospacedDigit()
                            .foregroundColor(Theme.accent)
                        Text(hit.text).font(.caption).foregroundColor(.white).lineLimit(1)
                        Spacer()
                        Text(hit.origin).font(.caption2).foregroundColor(Theme.secondary)
                    }
                    .padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(isPresented: $showingShare) {
            ShareSheet(items: shareItems)
        }
    }

    private func toolButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.caption)
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Theme.cardLight).cornerRadius(9)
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
                    Text(label).font(.caption2).bold().foregroundColor(Theme.accent)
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
                                        Text(label).font(.caption2).bold()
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
                            VodCell(item: rel).frame(width: 104)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func setup() async {
        if groups.isEmpty, let source = source {
            detail = try? await CMSService.fetchDetail(base: source.url, id: item.id)
        }
        // 定位初始集（继续观看进来时）
        if let initial = initialEpisodeURL {
            outer: for (gi, group) in groups.enumerated() {
                for (ei, ep) in group.episodes.enumerated() where ep.url == initial {
                    groupIndex = gi; episodeIndex = ei; episodePage = ei / 20
                    break outer
                }
            }
        }
        if !started {
            started = true
            playCurrent(resume: true)
        }
        probeAllLines()
        loadRelated()
    }

    private func playCurrent(resume: Bool) {
        guard let ep = currentEpisode else { return }
        var resumeAt: Double = 0
        let recordID = (source?.url ?? shown.sourceURL) + "|" + shown.id + "|" + ep.url
        if resume, let record = history.records.first(where: { $0.id == recordID }),
           record.position > 5, record.duration == 0 || record.position < record.duration - 10 {
            resumeAt = record.position
        }
        history.upsert(WatchRecord(
            id: recordID, vodID: shown.id, name: shown.name, pic: shown.pic,
            remarks: shown.remarks, episodeName: ep.name, episodeURL: ep.url,
            sourceName: source?.name ?? shown.sourceName,
            sourceURL: source?.url ?? shown.sourceURL,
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
                toolMessage = message + "（所有线路都试过了）"
            }
        }
        controller.load(urlString: ep.url, resumeAt: resumeAt)
        let activity = NSUserActivity(activityType: "app.cattv.ios.continueWatching")
        activity.title = "继续看 \(shown.name)"
        activity.isEligibleForSearch = true
        activity.isEligibleForPrediction = true
        activity.suggestedInvocationPhrase = "在 CatTV 继续看"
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
        let recordID = (source?.url ?? shown.sourceURL) + "|" + shown.id + "|" + ep.url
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
            PlayerSurface(
                controller: controller, title: title,
                onBack: { presentationMode.wrappedValue.dismiss() },
                onFullscreen: { fullscreen.toggle() },
                isFullscreen: fullscreen)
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
            controller.onProgress = nil
            controller.stop()
            if let record = record, controller.current > 0 {
                history.updateProgress(id: record.id, position: controller.current, duration: controller.duration)
            }
        }
    }
}
