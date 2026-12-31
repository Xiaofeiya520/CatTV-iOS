import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer

// MARK: - 原生播放器（AVPlayer）
// 照 MarcoMovie 的原生播放思路自己写：控制层/手势在 SwiftUI，
// 弹幕二期已以 Canvas overlay 接入（Danmaku.swift）。返回即停声，
// 全屏默认完整显示不裁剪。

enum PictureMode: String, CaseIterable {
    case fit = "适应", fill = "填充", stretch = "拉伸"
    var gravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .stretch: return .resize
        }
    }
}

final class PlayerController: ObservableObject {
    let player = AVPlayer()
    @Published var isPlaying = false
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var buffered: Double = 0
    @Published var rate: Float = 1
    @Published var loading = true
    @Published var failed = false
    var onEnded: (() -> Void)?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private(set) var stopped = false

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            guard let self = self, !self.stopped else { return }
            self.current = time.seconds.isFinite ? time.seconds : 0
            if let item = self.player.currentItem {
                let d = item.duration.seconds
                self.duration = d.isFinite ? d : 0
                self.loading = item.status == .unknown
                    || (self.isPlaying && !item.isPlaybackLikelyToKeepUp
                        && item.loadedTimeRanges.isEmpty)
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(itemEnded),
            name: .AVPlayerItemDidPlayToEndTime, object: nil)
    }

    @objc private func itemEnded() { onEnded?() }

    func load(urlString: String, resume: Double = 0) {
        stopped = false
        failed = false
        loading = true
        guard let url = URL(string: urlString) else { failed = true; loading = false; return }
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
            ]
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 30
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.status == .failed { self.failed = true; self.loading = false }
                if item.status == .readyToPlay { self.loading = false }
            }
        }
        bufferObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                if let range = item.loadedTimeRanges.first?.timeRangeValue {
                    self?.buffered = range.start.seconds + range.duration.seconds
                }
            }
        }
        player.replaceCurrentItem(with: item)
        player.rate = rate
        if resume > 5 {
            player.seek(to: CMTime(seconds: resume, preferredTimescale: 600))
        }
        play()
    }

    func play() {
        guard !stopped else { return }
        player.playImmediately(atRate: rate)
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, max(duration - 0.1, 0)))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        current = target
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if isPlaying { player.rate = newRate }
    }

    /// 返回即停声：先暂停静音，再清 item，异步回调全部拦截
    func stop() {
        stopped = true
        player.pause()
        player.isMuted = true
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        statusObservation?.invalidate()
        bufferObservation?.invalidate()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    deinit {
        if let observer = timeObserver { player.removeTimeObserver(observer) }
        NotificationCenter.default.removeObserver(self)
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity
    var onLayerReady: (AVPlayerLayer) -> Void

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        view.backgroundColor = .black
        DispatchQueue.main.async { onLayerReady(view.playerLayer) }
        return view
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.videoGravity = gravity
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// 系统音量调节（MPVolumeView 隐藏滑杆）
enum SystemVolume {
    private static let volumeView = MPVolumeView(frame: .zero)
    static func set(_ value: Float) {
        let slider = volumeView.subviews.compactMap { $0 as? UISlider }.first
        slider?.value = max(0, min(1, value))
    }
    static var current: Float {
        AVAudioSession.sharedInstance().outputVolume
    }
}

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var store: SourceStore
    @StateObject private var controller = PlayerController()
    @StateObject private var danmaku = DanmakuLoader()
    @AppStorage("cattv.danmaku.enabled") private var danmakuEnabled = true
    /// 手动重匹配的弹幕片名：切集后继续用它对集，不能每集退回原片名
    @State private var danmakuTitleOverride: String?
    @State var context: PlayContext
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var pictureMode: PictureMode = .fit
    @State private var showEpisodes = false
    @State private var showDanmaku = false
    @State private var showLines = false
    @State private var showRates = false
    @State private var showPicture = false
    @State private var hint = ""
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var pipController: AVPictureInPictureController?
    @State private var hideTask: DispatchWorkItem?
    @State private var longPressing = false
    @State private var rateBeforeBoost: Float = 1
    @State private var dragStart: (time: Double, brightness: CGFloat, volume: Float)?

    private var episode: Episode {
        context.groups[context.groupIndex].episodes[context.episodeIndex]
    }
    private var title: String { "\(context.item.name) \(episode.name)" }
    private let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                PlayerLayerView(player: controller.player, gravity: pictureMode.gravity) { layer in
                    if AVPictureInPictureController.isPictureInPictureSupported() {
                        pipController = AVPictureInPictureController(playerLayer: layer)
                    }
                }
                .ignoresSafeArea()
                DanmakuOverlay(items: danmaku.items, version: danmaku.version,
                               player: controller.player,
                               isPlaying: controller.isPlaying,
                               pausedTime: scrubbing ? scrubValue : controller.current)
                    .ignoresSafeArea()
                gestureLayer(size: geo.size)
                if controller.loading && !controller.failed {
                    ProgressView().tint(.white).scaleEffect(1.4)
                }
                if controller.failed {
                    VStack(spacing: 10) {
                        Text("播放失败").foregroundColor(.white)
                        Button("换线路试试") { showLines = true }
                            .foregroundColor(Theme.accent)
                    }
                }
                if !hint.isEmpty {
                    Text(hint)
                        .font(.subheadline).foregroundColor(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Color.black.opacity(0.55)).cornerRadius(18)
                        .transition(.opacity)
                }
                if locked {
                    VStack {
                        Spacer()
                        HStack {
                            Button { locked = false; showControls() } label: {
                                Image(systemName: "lock.open.fill")
                                    .foregroundColor(.white)
                                    .frame(width: 48, height: 48)
                                    .glass(cornerRadius: 24)
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.leading, 16)
                } else if controlsVisible {
                    controls
                }
                if showEpisodes { episodePanel }
                if showLines { linePanel }
                if showDanmaku {
                    DanmakuSettingsPanel(
                        status: danmaku.status,
                        currentTitle: danmakuTitleOverride ?? context.item.name,
                        onClose: { showDanmaku = false },
                        onRematch: { rematchDanmaku(title: $0) })
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            controller.onEnded = { playNext() }
            controller.load(urlString: episode.url, resume: context.resume)
            loadDanmaku()
            showControls()
        }
        .onDisappear {
            saveHistory()
            danmaku.cancel()
            controller.stop()
        }
    }

    // MARK: 控制层

    private var controls: some View {
        VStack {
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").foregroundColor(.white)
                        .frame(width: 38, height: 38).glass(cornerRadius: 19)
                }
                VStack(alignment: .leading, spacing: 2) { Text(context.item.name).foregroundColor(.white).font(.system(size: 16, weight: .semibold)).lineLimit(1); Text(episode.name).foregroundColor(.white.opacity(0.7)).font(.system(size: 12)).lineLimit(1) }
                Spacer()
            }
            Spacer()
            if !controller.isPlaying && !controller.loading {
                Button { controller.play(); showControls() } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 30)).foregroundColor(.white)
                        .frame(width: 72, height: 72).glass(cornerRadius: 36)
                }
                Spacer()
            }
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Text(timeText(scrubbing ? scrubValue : controller.current))
                        .font(.caption).foregroundColor(.white)
                    Slider(value: Binding(
                        get: { scrubbing ? scrubValue : controller.current },
                        set: { scrubValue = $0 }
                    ), in: 0...max(controller.duration, 1)) { editing in
                        scrubbing = editing
                        if !editing { controller.seek(to: scrubValue) }
                        showControls()
                    }
                    .accentColor(.white)
                    Text(timeText(controller.duration))
                        .font(.caption).foregroundColor(.white.opacity(0.7))
                }
                HStack(spacing: 8) {
                    controlButton(controller.isPlaying ? "pause.fill" : "play.fill") {
                        controller.toggle(); showControls()
                    }
                    Spacer()
                    textButton("选集") { showEpisodes = true }
                    textButton("线路") { showLines = true }
                    Button { showDanmaku = true } label: {
                        Text("弹幕").font(.caption)
                            .foregroundColor(danmakuEnabled
                                             ? .white : .white.opacity(0.45))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .glass(cornerRadius: 16)
                    }
                    Menu {
                        ForEach(rates, id: \.self) { r in
                            Button {
                                controller.setRate(r)
                            } label: {
                                if controller.rate == r {
                                    Label(rateText(r), systemImage: "checkmark")
                                } else { Text(rateText(r)) }
                            }
                        }
                    } label: {
                        Text(controller.rate == 1 ? "倍速" : rateText(controller.rate))
                            .font(.caption).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .glass(cornerRadius: 16)
                    }
                    Menu {
                        ForEach(PictureMode.allCases, id: \.self) { mode in
                            Button {
                                pictureMode = mode
                            } label: {
                                if pictureMode == mode {
                                    Label(mode.rawValue, systemImage: "checkmark")
                                } else { Text(mode.rawValue) }
                            }
                        }
                    } label: {
                        Text(pictureMode == .fit ? "画面" : pictureMode.rawValue)
                            .font(.caption).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .glass(cornerRadius: 16)
                    }
                    controlButton("lock.fill") { locked = true }
                    controlButton("pip.enter") {
                        pipController?.startPictureInPicture()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.5)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private func controlButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).foregroundColor(.white)
                .frame(width: 38, height: 38).glass(cornerRadius: 19)
        }
    }

    private func textButton(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.caption).foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .glass(cornerRadius: 16)
        }
    }

    private var episodePanel: some View {
        sidePanel(title: "选集", close: { showEpisodes = false }) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 10)], spacing: 10) {
                ForEach(Array(context.groups[context.groupIndex].episodes.enumerated()),
                        id: \.offset) { index, ep in
                    Button(ep.name) {
                        showEpisodes = false
                        switchEpisode(index)
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity).padding(.vertical, 9)
                    .background(index == context.episodeIndex
                                ? Color.white : Color.white.opacity(0.12))
                    .foregroundColor(index == context.episodeIndex ? .black : .white)
                    .cornerRadius(10)
                }
            }
        }
    }

    private var linePanel: some View {
        sidePanel(title: "线路", close: { showLines = false }) {
            VStack(spacing: 10) {
                ForEach(Array(context.groups.enumerated()), id: \.offset) { index, group in
                    Button {
                        showLines = false
                        switchLine(index)
                    } label: {
                        HStack {
                            Text(group.name).font(.subheadline)
                            Spacer()
                            Text("\(group.episodes.count)集").font(.caption)
                                .foregroundColor(.secondary)
                            if index == context.groupIndex {
                                Image(systemName: "checkmark")
                                    .foregroundColor(Theme.accent)
                            }
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.1)).cornerRadius(10)
                        .foregroundColor(.white)
                    }
                }
            }
        }
    }

    private func sidePanel<Content: View>(title: String, close: @escaping () -> Void,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Color.black.opacity(0.35).onTapGesture { close() }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(title).font(.headline).foregroundColor(.white)
                    Spacer()
                    Button { close() } label: {
                        Image(systemName: "xmark").foregroundColor(.white)
                    }
                }
                ScrollView { content() }
            }
            .padding(16)
            .frame(width: min(340, UIScreen.main.bounds.width * 0.85))
            .background(.ultraThinMaterial)
        }
        .ignoresSafeArea()
    }

    // MARK: 手势

    private func tapZone(doubleAction: @escaping () -> Void) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard !locked else { return }
                doubleAction()
                showControls()
            }
            .onTapGesture {
                if locked { return }
                controlsVisible.toggle()
                if controlsVisible { showControls() }
            }
    }

    private func gestureLayer(size: CGSize) -> some View {
        HStack(spacing: 0) {
            tapZone { controller.seek(to: controller.current - 10); showHint("⏪ 10秒") }
            tapZone { controller.toggle() }
            tapZone { controller.seek(to: controller.current + 10); showHint("10秒 ⏩") }
        }
            .onLongPressGesture(minimumDuration: 0.4, pressing: { pressing in
                guard !locked else { return }
                if pressing && controller.isPlaying && controller.rate < 2 {
                    longPressing = true
                    rateBeforeBoost = controller.rate
                    controller.player.rate = 2
                    showHint("2.0x")
                } else if !pressing && longPressing {
                    longPressing = false
                    controller.player.rate = rateBeforeBoost
                    hideHint()
                }
            }) {}
            .gesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { value in
                        guard !locked else { return }
                        if dragStart == nil {
                            dragStart = (controller.current,
                                         UIScreen.main.brightness,
                                         SystemVolume.current)
                        }
                        guard let start = dragStart else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) >= abs(dy) * 1.4 {
                            let delta = Double(dx / max(size.width, 1)) * 120
                            let target = max(0, min(start.time + delta,
                                                    max(controller.duration - 0.1, 0)))
                            scrubbing = true
                            scrubValue = target
                            showHint("\(timeText(target))  \(delta >= 0 ? "+" : "")\(Int(delta))秒")
                        } else if value.startLocation.x < size.width / 2 {
                            let brightness = start.brightness - dy / max(size.height, 1)
                            UIScreen.main.brightness = max(0, min(1, brightness))
                            showHint("亮度 \(Int(UIScreen.main.brightness * 100))%")
                        } else {
                            let volume = start.volume - Float(dy / max(size.height, 1))
                            SystemVolume.set(volume)
                            showHint("音量 \(Int(max(0, min(1, volume)) * 100))%")
                        }
                    }
                    .onEnded { value in
                        guard !locked else { dragStart = nil; return }
                        if scrubbing
                            && abs(value.translation.width) >= abs(value.translation.height) * 1.4 {
                            controller.seek(to: scrubValue)
                        }
                        scrubbing = false
                        dragStart = nil
                        hideHint()
                        showControls()
                    }
            )
    }

    // MARK: 切换与记录

    private func switchEpisode(_ index: Int) {
        saveHistory()
        context.episodeIndex = index
        controller.load(urlString: episode.url)
        loadDanmaku()
        showControls()
    }

    // MARK: 弹幕

    private func loadDanmaku() {
        // 手动改了片名就不再带原片的年份/类型打分，避免纠正被旧元数据否掉
        danmaku.load(
            sources: store.danmakuSources,
            title: danmakuTitleOverride ?? context.item.name,
            episode: episode.name,
            year: danmakuTitleOverride == nil ? context.item.year : "",
            typeName: danmakuTitleOverride == nil ? context.item.typeName : "",
            episodeIndex: context.episodeIndex + 1,
            episodeCount: context.groups[context.groupIndex].episodes.count)
    }

    private func rematchDanmaku(title: String) {
        danmakuTitleOverride = title == context.item.name ? nil : title
        loadDanmaku()
    }

    private func switchLine(_ index: Int) {
        // 换线路保持同一集（按集名找，找不到用同序号）
        let name = episode.name
        context.groupIndex = index
        let episodes = context.groups[index].episodes
        if let found = episodes.firstIndex(where: { $0.name == name }) {
            context.episodeIndex = found
        } else {
            context.episodeIndex = min(context.episodeIndex, episodes.count - 1)
        }
        controller.load(urlString: episode.url, resume: controller.current)
        showControls()
    }

    private func playNext() {
        let episodes = context.groups[context.groupIndex].episodes
        if context.episodeIndex + 1 < episodes.count {
            switchEpisode(context.episodeIndex + 1)
        }
    }

    private func saveHistory() {
        guard controller.duration > 0 else { return }
        history.upsert(WatchRecord(
            id: context.item.sourceURL + "|" + context.item.id,
            vodID: context.item.id,
            name: context.item.name,
            pic: context.item.pic,
            remarks: context.item.remarks,
            episodeName: episode.name,
            episodeURL: episode.url,
            sourceName: context.item.sourceName,
            sourceURL: context.item.sourceURL,
            position: controller.current,
            duration: controller.duration,
            updatedAt: Date()))
    }

    private func showControls() {
        controlsVisible = true
        hideTask?.cancel()
        let task = DispatchWorkItem {
            if controller.isPlaying && !showEpisodes && !showLines && !showDanmaku {
                controlsVisible = false
            }
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: task)
    }

    private func showHint(_ text: String) {
        withAnimation { hint = text }
    }

    private func hideHint() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            withAnimation { hint = "" }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func rateText(_ rate: Float) -> String {
        rate == 1 ? "1.0x" : String(format: "%.2gx", rate)
    }
}
