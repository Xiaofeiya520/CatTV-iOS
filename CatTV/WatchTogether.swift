import SwiftUI
import UIKit

// MARK: - 一起看（v4.8）
//
// 无自建服务器：走公共 MQTT broker（EMQX 优先、HiveMQ 兜底）的 WebSocket 通道，
// 房间码即 topic 后缀。房主权威：房主广播播放状态（集数/进度/播放暂停/倍速），
// 观众自动跟随；双方可聊天。公共通道无鉴权，知道房间码的人都能进，
// 所以房间码不要公开发。v4.7：底部一起看输房间码自动进房，收到房主状态后
// 自动打开房主影片（影视同步）并对齐集数/进度/播放暂停/倍速（进度同步）。
// v4.8：大家都输同一个房间号加入、房间里没有房主时，正在播放影片的人
// 会自动接管为房主并广播，加入者随即自动打开房主影片并同步进度。

struct WatchChatMessage: Identifiable {
    var id: String
    var sender: String
    var name: String
    var text: String
    var isSystem: Bool
    var date: Date
}

private struct WatchPayload: Codable {
    var id: String
    var sender: String
    var name: String
    var kind: String // state / chat / hello / presence / bye
    var text: String?
    var title: String?
    var episode: String?
    var pic: String?
    var year: String?
    var typeName: String?
    var remarks: String?
    var score: String?
    var area: String?
    var actor: String?
    var position: Double?
    var duration: Double?
    var playing: Bool?
    var rate: Double?
    var host: Bool?
    var claimed: Bool?
    var ts: Double
}

// MARK: - 最小 MQTT 3.1.1 客户端（WebSocket，QoS 0）

final class MQTTWSClient: NSObject, URLSessionWebSocketDelegate {
    var onMessage: ((Data) -> Void)?
    var onStatus: ((Bool, String) -> Void)?

    private static let brokers = [
        "wss://broker.emqx.io:8084/mqtt",
        "wss://broker.hivemq.com:8884/mqtt"
    ]
    private var brokerIndex = 0
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var topic = ""
    private var buffer: [UInt8] = []
    private var intentionalClose = false
    private var connected = false
    private var pingTimer: Timer?
    private var reconnectWork: DispatchWorkItem?

    func connect(topic: String) {
        self.topic = topic
        intentionalClose = false
        openSocket()
    }

    func disconnect() {
        intentionalClose = true
        reconnectWork?.cancel(); reconnectWork = nil
        pingTimer?.invalidate(); pingTimer = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel(); session = nil
        connected = false
        buffer = []
    }

    private func openSocket() {
        guard let url = URL(string: Self.brokers[brokerIndex]) else { return }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue("mqtt", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let task = session.webSocketTask(with: request)
        self.task = task
        buffer = []
        task.resume()
        receiveLoop()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol chosenProtocol: String?) {
        // CONNECT：MQTT 3.1.1，clean session，keepalive 60s
        var body: [UInt8] = []
        body += Self.utf8Field("MQTT")
        body += [0x04, 0x02, 0x00, 0x3C]
        body += Self.utf8Field("cattv-" + UUID().uuidString.prefix(12))
        sendPacket(header: 0x10, body: body)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        handleDrop()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { handleDrop() }
    }

    private func handleDrop() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleDrop() }
            return
        }
        guard !intentionalClose else { return }
        let wasConnected = connected
        connected = false
        pingTimer?.invalidate(); pingTimer = nil
        task = nil
        session?.invalidateAndCancel(); session = nil
        onStatus?(false, wasConnected ? "连接断开，重连中…" : "连接失败，换线路重试…")
        brokerIndex = (brokerIndex + 1) % Self.brokers.count
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.intentionalClose else { return }
            self.openSocket()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self = self, !self.intentionalClose else { return }
            switch result {
            case .success(let message):
                switch message {
                case .data(let data): self.buffer += [UInt8](data)
                case .string(let text): self.buffer += [UInt8](text.utf8)
                @unknown default: break
                }
                self.parseBuffer()
                self.receiveLoop()
            case .failure:
                self.handleDrop()
            }
        }
    }

    private func parseBuffer() {
        while true {
            guard buffer.count >= 2 else { return }
            // 解析剩余长度（变长编码）
            var multiplier = 1
            var remaining = 0
            var index = 1
            var lengthComplete = false
            while index < buffer.count && index <= 4 {
                let byte = buffer[index]
                remaining += Int(byte & 0x7F) * multiplier
                multiplier *= 128
                index += 1
                if byte & 0x80 == 0 { lengthComplete = true; break }
            }
            guard lengthComplete else { return }
            guard buffer.count >= index + remaining else { return }
            let header = buffer[0]
            let body = Array(buffer[index..<(index + remaining)])
            buffer.removeFirst(index + remaining)
            handlePacket(header: header, body: body)
        }
    }

    private func handlePacket(header: UInt8, body: [UInt8]) {
        switch header & 0xF0 {
        case 0x20: // CONNACK
            guard body.count >= 2, body[1] == 0 else {
                onStatus?(false, "连接被拒绝，重连中…")
                handleDrop()
                return
            }
            // SUBSCRIBE QoS 0
            var sub: [UInt8] = [0x00, 0x01]
            sub += Self.utf8Field(topic)
            sub += [0x00]
            sendPacket(header: 0x82, body: sub)
            connected = true
            onStatus?(true, "已连接")
            pingTimer?.invalidate()
            pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                self?.sendPacket(header: 0xC0, body: [])
            }
        case 0x30: // PUBLISH
            guard body.count >= 2 else { return }
            let topicLength = Int(body[0]) << 8 | Int(body[1])
            var offset = 2 + topicLength
            let qos = (header >> 1) & 0x03
            if qos > 0 { offset += 2 }
            guard offset <= body.count else { return }
            onMessage?(Data(body[offset...]))
        default:
            break // SUBACK / PINGRESP 等忽略
        }
    }

    func publish(_ payload: Data) {
        guard connected else { return }
        var body = Self.utf8Field(topic)
        body += [UInt8](payload)
        sendPacket(header: 0x30, body: body)
    }

    private func sendPacket(header: UInt8, body: [UInt8]) {
        var packet: [UInt8] = [header]
        var length = body.count
        repeat {
            var byte = UInt8(length % 128)
            length /= 128
            if length > 0 { byte |= 0x80 }
            packet.append(byte)
        } while length > 0
        packet += body
        task?.send(.data(Data(packet))) { [weak self] error in
            if error != nil { self?.handleDrop() }
        }
    }

    private static func utf8Field(_ text: String) -> [UInt8] {
        let bytes = [UInt8](text.utf8)
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
    }
}

// MARK: - 一起看管理器

final class WatchTogetherManager: ObservableObject {
    /// 全局共享：设置里加入房间后，进播放页还是同一个房间
    static let shared = WatchTogetherManager()
    @Published var roomCode = ""
    @Published var isHost = false
    @Published var connected = false
    @Published var statusText = ""
    @Published var messages: [WatchChatMessage] = []
    @Published var memberCount = 0
    @Published var memberNames: [String] = []
    @Published var pendingRequest: String? // 房主收到观众申请：pause/play/forward
    @Published var pendingRequestFrom = ""
    @Published var floatingChats: [WatchChatMessage] = []
    @Published var notice = ""
    @Published var hostTitle = ""      // 房主正在看的影片（影视同步）
    @Published var hostEpisode = ""
    @Published var hostPosition: Double = 0
    @Published var hostDuration: Double = 0
    @Published var hostPlaying = false
    @Published var hostPic = ""
    @Published var hostYear = ""
    @Published var hostTypeName = ""
    @Published var hostRemarks = ""
    @Published var hostScore = ""
    @Published var hostArea = ""
    @Published var hostActor = ""
    @Published var autoOpenTitle: String? // 待自动打开的房主影片，ContentView 消费
    var autoOpenEpisode = ""
    @Published var nickname: String {
        didSet { UserDefaults.standard.set(nickname, forKey: "cattv.watch.nickname") }
    }

    weak var controller: PlayerController?
    var title = ""
    var episode = ""
    var pic = ""
    var year = ""
    var typeName = ""
    var remarks = ""
    var score = ""
    var area = ""
    var actor = ""
    var onSyncEpisode: ((String) -> Void)?

    private let client = MQTTWSClient()
    private let senderID = UUID().uuidString
    private var timer: Timer?
    private var presence: [String: (name: String, date: Date)] = [:]
    private var seenChatIDs = Set<String>()
    private var lastBroadcastAt = Date.distantPast
    private var lastPresenceAt = Date.distantPast
    private var lastPlaying: Bool?
    private var lastPosition: Double = 0
    private var lastEpisode = ""
    private var autoOpenArmed = false  // 只在进房/房主换片时自动打开，手动关掉不反复弹
    private var lastHostTitle = ""
    private var claimedHost = false    // 无房主时自动接管的房主（区别于创建房间的房主）
    private var joinedAt = Date.distantPast
    private var hostSeenAt: Date?
    private var lastSyncRequestAt = Date.distantPast
    private var autoOpenAttemptAt: Date?
    private var autoOpenAttempts = 0
    private var pendingChats: [WatchPayload] = [] // 未连接时发的聊天，连上后补发

    var inRoom: Bool { !roomCode.isEmpty }

    init(controller: PlayerController? = nil) {
        self.controller = controller
        if let saved = UserDefaults.standard.string(forKey: "cattv.watch.nickname"), !saved.isEmpty {
            nickname = saved
        } else {
            nickname = "猫友\(Int.random(in: 100...999))"
        }
        client.onStatus = { [weak self] ok, text in
            guard let self = self else { return }
            self.connected = ok
            self.statusText = text
            if ok {
                self.send(kind: self.isHost ? "state" : "hello")
                if self.isHost { self.broadcastState(force: true) }
                let queued = self.pendingChats
                self.pendingChats = []
                queued.forEach { self.publish($0) }
            }
        }
        client.onMessage = { [weak self] data in self?.handle(data) }
    }

    deinit {
        timer?.invalidate()
        client.disconnect()
    }

    func createRoom() {
        let charset = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        let code = String((0..<6).map { _ in charset.randomElement() ?? "A" })
        join(code: code, asHost: true)
    }

    func joinRoom(code raw: String) -> Bool {
        let code = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard code.count == 6 else {
            statusText = "房间码是 6 位"
            return false
        }
        join(code: code, asHost: false)
        return true
    }

    private func join(code: String, asHost: Bool) {
        leave(sendBye: false)
        roomCode = code
        isHost = asHost
        messages = []
        seenChatIDs = []
        presence = [senderID: (nickname, Date())]
        memberCount = 1
        notice = ""
        hostTitle = ""; hostEpisode = ""
        hostPosition = 0; hostDuration = 0; hostPlaying = false
        hostPic = ""; hostYear = ""; hostTypeName = ""; hostRemarks = ""
        hostScore = ""; hostArea = ""; hostActor = ""
        autoOpenTitle = nil; autoOpenEpisode = ""
        lastHostTitle = ""
        autoOpenArmed = !asHost // 观众进房后自动打开房主影片并同步进度
        claimedHost = false
        joinedAt = Date()
        hostSeenAt = asHost ? Date() : nil
        lastSyncRequestAt = Date.distantPast
        autoOpenAttemptAt = nil; autoOpenAttempts = 0
        statusText = "连接中…"
        lastPlaying = nil
        lastEpisode = episode
        client.connect(topic: "cattv/watch/v1/" + code)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        appendSystem(asHost ? "房间已创建，把房间码发给朋友" : "已加入房间，等待房主同步…")
    }

    func leave(sendBye: Bool = true) {
        if inRoom && sendBye { send(kind: "bye") }
        timer?.invalidate(); timer = nil
        client.disconnect()
        roomCode = ""
        isHost = false
        connected = false
        statusText = ""
        notice = ""
        memberCount = 0
        memberNames = []
        pendingRequest = nil
        floatingChats = []
        hostTitle = ""; hostEpisode = ""
        hostPosition = 0; hostDuration = 0; hostPlaying = false
        hostPic = ""; hostYear = ""; hostTypeName = ""; hostRemarks = ""
        hostScore = ""; hostArea = ""; hostActor = ""
        autoOpenTitle = nil; autoOpenEpisode = ""
        autoOpenArmed = false; lastHostTitle = ""
        claimedHost = false; hostSeenAt = nil
        autoOpenAttemptAt = nil; autoOpenAttempts = 0
        pendingChats = []
        presence = [:]
    }

    func sendChat(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard inRoom, !text.isEmpty else { return }
        let payload = makePayload(kind: "chat", text: String(text.prefix(200)))
        if connected { publish(payload) } else { pendingChats.append(payload) }
        appendChat(id: payload.id, sender: senderID, name: nickname, text: payload.text ?? text)
    }

    static func requestLabel(_ action: String) -> String {
        switch action {
        case "pause": return "暂停"
        case "play": return "播放"
        case "forward": return "快进 10 秒"
        default: return action
        }
    }

    /// 观众申请暂停/播放/快进（参考 ZViewer 房主控制+观众申请的想法，独立实现）
    func sendRequest(_ action: String) {
        guard inRoom, !isHost else { return }
        let payload = makePayload(kind: "request", text: action)
        if connected { publish(payload) } else { pendingChats.append(payload) }
        appendSystem("已向房主申请\(Self.requestLabel(action))")
    }

    func approveRequest() {
        guard isHost, let action = pendingRequest, let controller = controller else {
            pendingRequest = nil
            return
        }
        var intendedPlaying = controller.isPlaying
        var intendedPosition = controller.current
        switch action {
        case "pause": controller.pause(); intendedPlaying = false
        case "play": controller.play(); intendedPlaying = true
        case "forward":
            controller.seek(by: 10)
            intendedPosition = controller.duration > 0
                ? min(controller.duration, controller.current + 10)
                : controller.current + 10
        default: break
        }
        appendSystem("已同意\(pendingRequestFrom)的申请：\(Self.requestLabel(action))")
        pendingRequest = nil
        // JS 状态回传有延迟：先按目标状态广播，稍后再补发两次真实状态，确保观众同步
        broadcastState(force: true, overridePlaying: intendedPlaying,
                       overridePosition: intendedPosition)
        for delay in [0.6, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.broadcastState(force: true)
            }
        }
    }

    func dismissRequest() { pendingRequest = nil }

    private func tick() {
        guard inRoom else { return }
        let now = Date()
        presence[senderID] = (nickname, now)
        presence = presence.filter { now.timeIntervalSince($0.value.date) < 25 }
        memberCount = max(1, presence.count)
        memberNames = presence.values.map { $0.name }.sorted()
        floatingChats = floatingChats.filter { now.timeIntervalSince($0.date) < 6 }
        guard connected else { return }
        if !isHost {
            if hostPlaying, !hostTitle.isEmpty {
                hostPosition = hostDuration > 0 ? min(hostDuration, hostPosition + 1) : hostPosition + 1
            }
            // 还没同步到房主影片：周期性请求房主广播，避免错过进房那一刻的状态
            if (hostTitle.isEmpty || title != hostTitle),
               now.timeIntervalSince(lastSyncRequestAt) >= 3 {
                lastSyncRequestAt = now
                send(kind: "syncRequest")
            }
            if now.timeIntervalSince(lastPresenceAt) >= 10 {
                lastPresenceAt = now
                send(kind: "presence")
            }
            // 大家都输同一个房间号加入、没有房主时：正在播放影片的人自动接管为房主
            if controller != nil, !title.isEmpty,
               now.timeIntervalSince(joinedAt) >= 6,
               hostSeenAt == nil || now.timeIntervalSince(hostSeenAt ?? now) >= 20 {
                isHost = true
                claimedHost = true
                hostSeenAt = now
                hostTitle = title; hostEpisode = episode; lastHostTitle = title
                autoOpenArmed = false
                appendSystem("房间里还没有房主，你已自动成为房主，正在同步影片和进度")
                broadcastState(force: true)
                return
            }
            // 自动打开被弹层挡住等情况下重试几次，直到播放页真正打开
            if autoOpenArmed, !hostTitle.isEmpty, autoOpenTitle == nil,
               controller == nil || title != hostTitle,
               autoOpenAttempts > 0, autoOpenAttempts < 8,
               let attemptAt = autoOpenAttemptAt,
               now.timeIntervalSince(attemptAt) >= 5 {
                autoOpenEpisode = hostEpisode
                autoOpenTitle = hostTitle
            }
            return
        }
        guard let controller = controller else { return }
        if isHost {
            hostTitle = title; hostEpisode = episode
            hostPosition = controller.current; hostDuration = controller.duration
            hostPlaying = controller.isPlaying
            let playingChanged = lastPlaying != nil && lastPlaying != controller.isPlaying
            let seeked = controller.isPlaying
                ? abs(controller.current - (lastPosition + 1)) > 2.5
                : abs(controller.current - lastPosition) > 2.5
            let episodeChanged = episode != lastEpisode
            if playingChanged || seeked || episodeChanged
                || now.timeIntervalSince(lastBroadcastAt) >= 3 {
                broadcastState(force: true)
            }
            lastPlaying = controller.isPlaying
            lastPosition = controller.current
            lastEpisode = episode
        }
    }

    private func broadcastState(force: Bool, overridePlaying: Bool? = nil, overridePosition: Double? = nil) {
        guard isHost, connected, let controller = controller else { return }
        lastBroadcastAt = Date()
        var payload = makePayload(kind: "state")
        payload.title = title
        payload.episode = episode
        payload.pic = pic; payload.year = year; payload.typeName = typeName
        payload.remarks = remarks; payload.score = score; payload.area = area; payload.actor = actor
        hostPic = pic; hostYear = year; hostTypeName = typeName; hostRemarks = remarks
        hostScore = score; hostArea = area; hostActor = actor
        payload.position = overridePosition ?? controller.current
        payload.duration = controller.duration
        payload.playing = overridePlaying ?? controller.isPlaying
        hostTitle = title; hostEpisode = episode
        hostPosition = payload.position ?? controller.current
        hostDuration = controller.duration
        hostPlaying = payload.playing ?? controller.isPlaying
        payload.rate = Double(controller.rate)
        publish(payload)
    }

    private func makePayload(kind: String, text: String? = nil) -> WatchPayload {
        WatchPayload(id: UUID().uuidString, sender: senderID, name: nickname,
                     kind: kind, text: text, title: nil, episode: nil,
                     pic: nil, year: nil, typeName: nil, remarks: nil,
                     score: nil, area: nil, actor: nil,
                     position: nil, duration: nil, playing: nil, rate: nil,
                     host: isHost, claimed: claimedHost,
                     ts: Date().timeIntervalSince1970)
    }

    private func send(kind: String) { publish(makePayload(kind: kind)) }

    private func publish(_ payload: WatchPayload) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        client.publish(data)
    }

    private func handle(_ data: Data) {
        guard let payload = try? JSONDecoder().decode(WatchPayload.self, from: data),
              payload.sender != senderID else { return }
        let isNew = presence[payload.sender] == nil
        presence[payload.sender] = (payload.name, Date())
        memberCount = max(1, presence.count)
        memberNames = presence.values.map { $0.name }.sorted()
        if payload.host == true || payload.kind == "state" {
            hostSeenAt = Date()
            // 自动接管的房主遇到创建房间的房主（或更优先的接管者）时让位
            if isHost, claimedHost,
               payload.claimed != true || payload.sender < senderID {
                isHost = false
                claimedHost = false
                autoOpenArmed = true
                appendSystem("已同步到房主进度")
            }
        }
        switch payload.kind {
        case "hello":
            appendSystem("\(payload.name) 加入了房间")
            if isHost { broadcastState(force: true) }
        case "syncRequest", "presence":
            if isHost { broadcastState(force: true) }
        case "bye":
            presence.removeValue(forKey: payload.sender)
            memberCount = max(1, presence.count)
            memberNames = presence.values.map { $0.name }.sorted()
            appendSystem("\(payload.name) 离开了房间")
        case "request":
            if isHost, let action = payload.text {
                pendingRequest = action
                pendingRequestFrom = payload.name
                appendSystem("\(payload.name) 申请\(Self.requestLabel(action))")
            }
        case "chat":
            if let text = payload.text, !text.isEmpty {
                appendChat(id: payload.id, sender: payload.sender, name: payload.name, text: text)
            }
        case "state":
            if isNew && !isHost { appendSystem("已同步到房主进度") }
            if !isHost { applyState(payload) }
        default:
            break
        }
    }

    /// ContentView 收到自动打开请求时调用：先记录尝试，播放页真正打开后再确认，
    /// 这样被弹层挡住时 tick 还能重试，不会一次失败就永远等待。
    func consumeAutoOpen() {
        autoOpenAttemptAt = Date()
        autoOpenAttempts += 1
        autoOpenTitle = nil
    }

    /// 面板里点击房主影视：打开同一部片并同步进度条
    func requestAutoOpen() {
        guard !isHost, !hostTitle.isEmpty else { return }
        autoOpenArmed = true
        autoOpenAttempts = 0
        autoOpenAttemptAt = nil
        autoOpenEpisode = hostEpisode
        notice = "正在打开房主影片《\(hostTitle)》并同步进度…"
        if autoOpenTitle == hostTitle { autoOpenTitle = nil }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.autoOpenTitle = self.hostTitle
        }
    }

    func confirmAutoOpened() {
        autoOpenArmed = false
        autoOpenTitle = nil
        autoOpenAttempts = 0
        autoOpenAttemptAt = nil
    }

    /// 播放页持续同步上下文；房主打开/切换影片时立即广播，加入者马上自动跟随
    func updateContext(controller: PlayerController, title: String,
                       episode: String, pic: String = "", year: String = "",
                       typeName: String = "", remarks: String = "", score: String = "",
                       area: String = "", actor: String = "",
                       onSyncEpisode: ((String) -> Void)?) {
        let changed = self.title != title || self.episode != episode || self.pic != pic
        self.controller = controller
        self.title = title
        self.episode = episode
        self.pic = pic; self.year = year; self.typeName = typeName
        self.remarks = remarks; self.score = score; self.area = area; self.actor = actor
        self.onSyncEpisode = onSyncEpisode
        if isHost, changed { broadcastState(force: true) }
    }

    private func applyState(_ payload: WatchPayload) {
        // 影视同步：记录房主影片，房主换片时重新允许自动打开
        if let film = payload.title, !film.isEmpty {
            if film != lastHostTitle {
                lastHostTitle = film
                if !isHost {
                    autoOpenArmed = true
                    autoOpenAttempts = 0
                    autoOpenAttemptAt = nil
                }
            }
            hostTitle = film
            hostEpisode = payload.episode ?? ""
        }
        if let pic = payload.pic { hostPic = pic }
        if let year = payload.year { hostYear = year }
        if let typeName = payload.typeName { hostTypeName = typeName }
        if let remarks = payload.remarks { hostRemarks = remarks }
        if let score = payload.score { hostScore = score }
        if let area = payload.area { hostArea = area }
        if let actor = payload.actor { hostActor = actor }
        if let position = payload.position { hostPosition = position }
        if let duration = payload.duration { hostDuration = duration }
        if let playing = payload.playing { hostPlaying = playing }
        // 还没打开影片（设置里进房）或打开的不是房主那部：自动打开房主影片
        if controller == nil || (!hostTitle.isEmpty && hostTitle != title) {
            if autoOpenArmed, !hostTitle.isEmpty {
                notice = "正在自动打开房主影片《\(hostTitle)》并同步进度…"
                autoOpenEpisode = hostEpisode
                if autoOpenTitle != hostTitle { autoOpenTitle = hostTitle }
            } else if !hostTitle.isEmpty {
                notice = "房主在看《\(hostTitle)》"
            }
            return
        }
        guard let controller = controller else { return }
        confirmAutoOpened()
        notice = ""
        if let hostEpisode = payload.episode, !hostEpisode.isEmpty, hostEpisode != episode {
            onSyncEpisode?(hostEpisode)
            return // 切集后等下一条状态再对齐进度
        }
        if let rate = payload.rate, abs(Double(controller.rate) - rate) > 0.01 {
            controller.setRate(Float(rate))
        }
        if let position = payload.position {
            var target = position
            if payload.playing == true {
                let elapsed = Date().timeIntervalSince1970 - payload.ts
                if elapsed > 0 && elapsed < 3 { target += elapsed }
            }
            if abs(controller.current - target) > 2.5 {
                controller.seek(to: target)
            }
        }
        if let playing = payload.playing {
            if playing { controller.play() } else { controller.pause() }
        }
    }

    private func appendChat(id: String, sender: String, name: String, text: String) {
        guard seenChatIDs.insert(id).inserted else { return }
        let message = WatchChatMessage(id: id, sender: sender, name: name,
                                       text: text, isSystem: false, date: Date())
        messages.append(message)
        floatingChats.append(message)
        if floatingChats.count > 3 { floatingChats.removeFirst(floatingChats.count - 3) }
        if messages.count > 80 { messages.removeFirst(messages.count - 80) }
    }

    private func appendSystem(_ text: String) {
        messages.append(WatchChatMessage(id: UUID().uuidString, sender: "",
                                         name: "", text: text, isSystem: true, date: Date()))
        if messages.count > 80 { messages.removeFirst(messages.count - 80) }
    }
}

// MARK: - 一起看界面（播放页详情栏内）

struct WatchTogetherSection: View {
    @ObservedObject var manager: WatchTogetherManager
    @ObservedObject var controller: PlayerController
    var title: String
    var episode: String
    var onSyncEpisode: (String) -> Void
    @State private var joinCode = ""
    @State private var chatText = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("一起看").font(.headline).foregroundColor(Theme.text)
                if manager.inRoom {
                    Text(manager.isHost ? "房主" : "观众")
                        .font(.caption2).fontWeight(.bold).foregroundColor(Theme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 3).liquidGlass(cornerRadius: 8)
                    Text("\(manager.memberCount) 人")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
                Spacer()
                if !manager.statusText.isEmpty {
                    Text(manager.statusText).font(.caption2).foregroundColor(Theme.secondary)
                }
            }
            if manager.inRoom {
                roomView
            } else {
                lobbyView
            }
        }
        .onAppear { syncContext() }
        .onChange(of: title) { _ in syncContext() }
        .onChange(of: episode) { _ in syncContext() }
        .padding(14)
        .liquidGlass(cornerRadius: 20)
    }

    private func syncContext() {
        manager.controller = controller
        manager.title = title
        manager.episode = episode
        manager.onSyncEpisode = onSyncEpisode
    }

    private var lobbyView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("昵称").font(.caption).foregroundColor(Theme.secondary)
                TextField("昵称", text: $manager.nickname)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .padding(.horizontal, 10).padding(.vertical, 7).liquidGlass(cornerRadius: 9)
            }
            HStack(spacing: 8) {
                Button {
                    syncContext()
                    manager.createRoom()
                } label: {
                    Text("创建房间").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Theme.accent.opacity(0.45)).liquidGlass(cornerRadius: 10)
                }
                .buttonStyle(.plain)
                TextField("房间码", text: $joinCode)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .autocapitalization(.allCharacters).disableAutocorrection(true)
                    .padding(.horizontal, 10).padding(.vertical, 7).liquidGlass(cornerRadius: 9)
                Button {
                    syncContext()
                    if manager.joinRoom(code: joinCode) { joinCode = "" }
                } label: {
                    Text("加入").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 16).padding(.vertical, 9).liquidGlass(cornerRadius: 10)
                }
                .buttonStyle(.plain)
            }
            Text("房主控制播放、暂停和进度，观众自动跟随；底部一起看输房间码自动进房，会自动打开房主影片并同步进度。房间码不要公开发。")
                .font(.caption2).foregroundColor(Theme.secondary)
        }
    }

    private var roomView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(manager.roomCode)
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Button {
                    UIPasteboard.general.string = manager.roomCode
                    copied = true
                } label: {
                    Text(copied ? "已复制" : "复制房间码").font(.caption)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 10).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    manager.leave()
                    copied = false
                } label: {
                    Text("离开").font(.caption).foregroundColor(.red)
                        .padding(.horizontal, 10).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                }
                .buttonStyle(.plain)
            }
            if !manager.notice.isEmpty {
                Text(manager.notice).font(.caption).foregroundColor(.orange)
            }
            if !manager.memberNames.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(manager.memberNames.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 4) {
                                Circle().fill(Color.green).frame(width: 7, height: 7)
                                Text(name).font(.caption2).foregroundColor(Theme.text)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .liquidGlass(cornerRadius: 12)
                        }
                    }
                }
            }
            if manager.isHost, let request = manager.pendingRequest {
                HStack(spacing: 8) {
                    Text("\(manager.pendingRequestFrom) 申请\(WatchTogetherManager.requestLabel(request))")
                        .font(.caption).foregroundColor(Theme.text)
                    Spacer()
                    Button { manager.approveRequest() } label: {
                        Text("同意").font(.caption).fontWeight(.bold).foregroundColor(Theme.text)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Theme.accent.opacity(0.45)).liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                    Button { manager.dismissRequest() } label: {
                        Text("忽略").font(.caption).foregroundColor(Theme.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !manager.isHost {
                HStack(spacing: 8) {
                    Text("向房主申请").font(.caption2).foregroundColor(Theme.secondary)
                    ForEach([("pause", "暂停"), ("play", "播放"), ("forward", "快进10秒")], id: \.0) { action, label in
                        Button { manager.sendRequest(action) } label: {
                            Text(label).font(.caption).foregroundColor(Theme.text)
                                .padding(.horizontal, 12).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(manager.messages) { message in
                            if message.isSystem {
                                Text(message.text).font(.caption2)
                                    .foregroundColor(Theme.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                            } else {
                                HStack(alignment: .top, spacing: 6) {
                                    Text(message.name).font(.caption).fontWeight(.bold)
                                        .foregroundColor(Theme.accent).lineLimit(1)
                                    Text(message.text).font(.caption)
                                        .foregroundColor(Theme.text)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Color.clear.frame(height: 1).id("watchBottom")
                    }
                    .padding(10)
                }
                .frame(height: 150)
                .liquidGlass(cornerRadius: 12)
                .onChange(of: manager.messages.count) { _ in
                    withAnimation { proxy.scrollTo("watchBottom", anchor: .bottom) }
                }
            }
            HStack(spacing: 8) {
                TextField("说点什么…", text: $chatText)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .padding(.horizontal, 10).padding(.vertical, 8).liquidGlass(cornerRadius: 10)
                    .onSubmit { sendChat() }
                Button { sendChat() } label: {
                    Text("发送").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Theme.accent.opacity(0.45)).liquidGlass(cornerRadius: 10)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func sendChat() {
        manager.sendChat(chatText)
        chatText = ""
    }
}



/// 底部一起看入口（v4.7）：输满 6 位房间码自动进房，
/// 收到房主状态后自动打开房主影片并同步集数/进度（影视同步+进度同步）。
struct WatchTogetherEntryView: View {
    @ObservedObject var manager: WatchTogetherManager = .shared
    @State private var joinCode = ""
    @State private var copied = false
    @State private var chatText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("一起看").font(.headline).foregroundColor(Theme.text)
                if manager.inRoom {
                    Text(manager.isHost ? "房主" : "观众")
                        .font(.caption2).fontWeight(.bold).foregroundColor(Theme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 3).liquidGlass(cornerRadius: 8)
                    Text("\(manager.memberCount) 人")
                        .font(.caption).foregroundColor(Theme.secondary)
                }
                Spacer()
                if !manager.statusText.isEmpty {
                    Text(manager.statusText).font(.caption2).foregroundColor(Theme.secondary)
                }
            }
            if manager.inRoom {
                roomView
            } else {
                lobbyView
            }
            Text("输入房间号自动进入房间；影视同步：自动打开房主正在看的影片；进度同步：自动对齐房主的集数、播放进度、暂停/播放和倍速。房间码不要公开发。")
                .font(.caption2).foregroundColor(Theme.secondary)
        }
        .padding(18)
        .liquidGlass(cornerRadius: 24)
    }

    private var lobbyView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("昵称").font(.caption).foregroundColor(Theme.secondary)
                TextField("昵称", text: $manager.nickname)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .padding(.horizontal, 10).padding(.vertical, 7).liquidGlass(cornerRadius: 9)
            }
            HStack(spacing: 8) {
                TextField("输入房间号（6 位）", text: $joinCode)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .autocapitalization(.allCharacters).disableAutocorrection(true)
                    .padding(.horizontal, 10).padding(.vertical, 9).liquidGlass(cornerRadius: 9)
                    .onChange(of: joinCode) { value in
                        // 输满 6 位自动进入房间，不用再点按钮
                        let code = value.uppercased().filter { $0.isLetter || $0.isNumber }
                        if code.count == 6, manager.joinRoom(code: code) {
                            joinCode = ""
                        }
                    }
                Button {
                    if manager.joinRoom(code: joinCode) { joinCode = "" }
                } label: {
                    Text("加入").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Theme.accent.opacity(0.45)).liquidGlass(cornerRadius: 10)
                }
                .buttonStyle(.plain)
                Button { manager.createRoom() } label: {
                    Text("创建房间").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 16).padding(.vertical, 9).liquidGlass(cornerRadius: 10)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var roomView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(manager.roomCode)
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.text)
                Button {
                    UIPasteboard.general.string = manager.roomCode
                    copied = true
                } label: {
                    Text(copied ? "已复制" : "复制房间码").font(.caption)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 10).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    manager.leave()
                    copied = false
                } label: {
                    Text("离开").font(.caption).foregroundColor(.red)
                        .padding(.horizontal, 10).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                }
                .buttonStyle(.plain)
            }
            if !manager.isHost {
                if manager.hostTitle.isEmpty {
                    Text("已进入房间，等待房主同步影片和进度；如果房间里还没有房主，打开影片的人会自动成为房主…")
                        .font(.caption).foregroundColor(Theme.secondary)
                } else {
                    Text("房主在看《\(manager.hostTitle)》\(manager.hostEpisode.isEmpty ? "" : " · \(manager.hostEpisode)")，正在同步影视和进度…")
                        .font(.caption).foregroundColor(Theme.accent)
                }
            } else {
                Text("把房间码发给朋友，他们点底部一起看输入就会自动进房，同步你正在看的影片和进度。")
                    .font(.caption).foregroundColor(Theme.secondary)
            }
            if !manager.notice.isEmpty {
                Text(manager.notice).font(.caption).foregroundColor(.orange)
            }
            if !manager.hostTitle.isEmpty { hostFilmCard }
            if !manager.memberNames.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(manager.memberNames.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 4) {
                                Circle().fill(Color.green).frame(width: 7, height: 7)
                                Text(name).font(.caption2).foregroundColor(Theme.text)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .liquidGlass(cornerRadius: 12)
                        }
                    }
                }
            }
            if manager.isHost, let request = manager.pendingRequest {
                HStack(spacing: 8) {
                    Text("\(manager.pendingRequestFrom) 申请\(WatchTogetherManager.requestLabel(request))")
                        .font(.caption).foregroundColor(Theme.text)
                    Spacer()
                    Button { manager.approveRequest() } label: {
                        Text("同意").font(.caption).fontWeight(.bold).foregroundColor(Theme.text)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Theme.accent.opacity(0.45)).liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                    Button { manager.dismissRequest() } label: {
                        Text("忽略").font(.caption).foregroundColor(Theme.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !manager.isHost {
                HStack(spacing: 8) {
                    Text("向房主申请").font(.caption2).foregroundColor(Theme.secondary)
                    ForEach([("pause", "暂停"), ("play", "播放"), ("forward", "快进10秒")], id: \.0) { action, label in
                        Button { manager.sendRequest(action) } label: {
                            Text(label).font(.caption).foregroundColor(Theme.text)
                                .padding(.horizontal, 12).padding(.vertical, 6).liquidGlass(cornerRadius: 9)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            chatView
        }
    }

    private var hostFilmCard: some View {
        Button { manager.requestAutoOpen() } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    PosterImage(urlString: manager.hostPic)
                        .frame(width: 72, height: 100)
                        .clipped().cornerRadius(10)
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.25), lineWidth: 1))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("房主正在看").font(.caption2).foregroundColor(Theme.secondary)
                        Text(manager.hostTitle).font(.headline).foregroundColor(Theme.text).lineLimit(2)
                        let detail = [manager.hostScore.isEmpty || manager.hostScore == "0" ? "" : "评分 \(manager.hostScore)",
                                      manager.hostYear, manager.hostArea, manager.hostTypeName,
                                      manager.hostRemarks, manager.hostEpisode]
                            .filter { !$0.isEmpty }.joined(separator: " · ")
                        if !detail.isEmpty {
                            Text(detail).font(.caption).foregroundColor(Theme.secondary).lineLimit(2)
                        }
                        if !manager.hostActor.isEmpty {
                            Text("主演：\(manager.hostActor)").font(.caption)
                                .foregroundColor(Theme.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill").foregroundColor(Theme.text)
                            Text(manager.isHost ? "正在观看" : "点击观看并同步进度")
                                .font(.caption).fontWeight(.bold).foregroundColor(Theme.text)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .liquidGlass(cornerRadius: 10)
                    }
                    Spacer(minLength: 0)
                }
                ProgressView(value: manager.hostDuration > 0
                             ? min(1, max(0, manager.hostPosition / manager.hostDuration)) : 0)
                    .progressViewStyle(.linear)
                    .tint(Theme.text)
                HStack {
                    Text(timeText(manager.hostPosition))
                    Spacer()
                    Text(manager.hostPlaying ? "播放中" : "已暂停")
                    Spacer()
                    Text(timeText(manager.hostDuration))
                }
                .font(.caption2).foregroundColor(Theme.secondary)
            }
            .padding(12)
            .liquidGlass(cornerRadius: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(manager.isHost)
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private var chatView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(manager.messages) { message in
                            if message.isSystem {
                                Text(message.text).font(.caption2)
                                    .foregroundColor(Theme.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                            } else {
                                HStack(alignment: .top, spacing: 6) {
                                    Text(message.name).font(.caption).fontWeight(.bold)
                                        .foregroundColor(Theme.accent).lineLimit(1)
                                    Text(message.text).font(.caption)
                                        .foregroundColor(Theme.text)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Color.clear.frame(height: 1).id("entryWatchBottom")
                    }
                    .padding(10)
                }
                .frame(height: 170)
                .liquidGlass(cornerRadius: 14)
                .onChange(of: manager.messages.count) { _ in
                    withAnimation { proxy.scrollTo("entryWatchBottom", anchor: .bottom) }
                }
            }
            HStack(spacing: 8) {
                TextField("说点什么…", text: $chatText)
                    .font(.subheadline).foregroundColor(Theme.text)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .liquidGlass(cornerRadius: 12)
                    .onSubmit { sendChat() }
                Button { sendChat() } label: {
                    Text("发送").font(.subheadline).fontWeight(.bold)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Theme.accent.opacity(0.45))
                        .liquidGlass(cornerRadius: 12)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .liquidGlass(cornerRadius: 16)
    }

    private func sendChat() {
        let text = chatText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        manager.sendChat(text)
        chatText = ""
    }
}

/// 聊天飘屏：面板关着时新聊天以液态玻璃气泡飘在播放器左上（参考 ZViewer 同屏互动想法）
struct WatchChatOverlay: View {
    @ObservedObject var manager: WatchTogetherManager
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(manager.floatingChats) { message in
                HStack(spacing: 6) {
                    Text(message.name).font(.caption2).fontWeight(.bold)
                        .foregroundColor(Theme.accent).lineLimit(1)
                    Text(message.text).font(.caption2).foregroundColor(.white).lineLimit(2)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.black.opacity(0.45))
                .liquidGlass(cornerRadius: 14)
            }
            Spacer()
        }
        .padding(.top, 56).padding(.leading, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.25), value: manager.floatingChats.count)
    }
}
