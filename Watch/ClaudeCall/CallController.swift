@preconcurrency import AVFAudio
@preconcurrency import CallKit
import ClaudeCallKit
import Foundation

struct CaptionLine: Identifiable {
    let id = UUID()
    let speaker: Speaker
    let text: String
}

/// CallKit の通話と、中継との WebSocket。
@MainActor
final class CallController: NSObject, ObservableObject, CXProviderDelegate {
    @Published private(set) var project: String?
    @Published private(set) var startedAt: Date?
    @Published private(set) var captions: [CaptionLine] = []
    /// いま見せている許可依頼。ほかの依頼は `waitingPermissions` に並ぶ。
    @Published private(set) var permission: PermissionPrompt?
    @Published private(set) var waitingPermissions = 0
    /// 見せている依頼が切り替わってから少し待つまで、答えを受け付けない。
    @Published private(set) var canDecide = false
    @Published private(set) var isMuted = false
    @Published private(set) var errorMessage: String?

    var isInCall: Bool { callUUID != nil }

    private static let missedCallTimeout: Duration = .seconds(30)
    private static let maxCaptions = 20

    private let api: RelayAPI
    private let provider: CXProvider
    private let callController = CXCallController()
    private var callUUID: UUID?
    private var sessionId: String?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var missedTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var permissions = PermissionQueue()
    private let audio = CallAudio()

    init(api: RelayAPI) {
        self.api = api
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    // MARK: 発信・終了・消音（画面から）

    func startCall(session: SessionInfo) {
        guard !isInCall else { return }
        Log.call.notice("発信します: \(session.project, privacy: .public)")
        errorMessage = nil
        let uuid = UUID()
        begin(uuid: uuid, session: session.id, project: session.project)
        let handle = CXHandle(type: .generic, value: session.project)
        let action = CXStartCallAction(call: uuid, handle: handle)
        action.isVideo = false
        request(action, uuid: uuid)
    }

    func endCall() {
        guard let uuid = callUUID else { return }
        Log.call.notice("終了を要求します")
        request(CXEndCallAction(call: uuid), uuid: uuid)
    }

    func toggleMute() {
        guard let uuid = callUUID else { return }
        request(CXSetMutedCallAction(call: uuid, muted: !isMuted), uuid: uuid)
    }

    /// ボタンが描画した依頼の `requestId` を受け取り、いま見せている依頼と一致するときだけ答える。
    func decide(requestId: String, _ behavior: PermissionBehavior) {
        guard let prompt = permissions.take(requestId: requestId, now: Date()) else { return }
        permissionsChanged()
        send(.permissionDecision(requestId: prompt.requestId, behavior: behavior))
    }

    /// 待ち行列の変更を画面へ反映する。見せる依頼が変わったときだけ、答えの受付を待ち直す。
    private func permissionsChanged() {
        waitingPermissions = max(permissions.prompts.count - 1, 0)
        guard permissions.current?.requestId != permission?.requestId else { return }
        settleTask?.cancel()
        settleTask = nil
        permission = permissions.current
        canDecide = false
        guard permission != nil else { return }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PermissionQueue.settleInterval))
            guard !Task.isCancelled else { return }
            self?.canDecide = true
        }
    }

    private func request(_ action: CXAction, uuid: UUID) {
        callController.request(CXTransaction(action: action)) { [weak self] error in
            guard let error else { return }
            Log.call.error("CallKit の要求に失敗しました: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self?.fail("通話を操作できません: \(error.localizedDescription)", uuid: uuid) }
        }
    }

    // MARK: 着信（VoIP プッシュ）

    /// VoIP プッシュのハンドラから戻る前に呼ぶ。
    func reportIncoming(dictionary: [AnyHashable: Any]) {
        guard let session = dictionary["session"] as? String, let project = dictionary["project"] as? String,
              !isInCall else {
            Log.call.error("着信の本文が不正か通話中です。報告して終えます")
            // 受け取ったからには必ず着信を報告する。本文が不正でも、通話中でも例外にしない。
            reportAndEnd(project: (dictionary["project"] as? String) ?? "Claude Code")
            return
        }
        let uuid = UUID()
        begin(uuid: uuid, session: session, project: project)
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: project)
        update.localizedCallerName = project
        update.hasVideo = false
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            guard let error else {
                Log.call.notice("reportNewIncomingCall に成功しました: \(project, privacy: .public)")
                return
            }
            Log.call.error("reportNewIncomingCall に失敗しました: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self?.fail("着信を報告できません: \(error.localizedDescription)", uuid: uuid) }
        }
        missedTask = Task { [weak self] in
            try? await Task.sleep(for: Self.missedCallTimeout)
            guard !Task.isCancelled else { return }
            self?.missCall(uuid: uuid)
        }
    }

    private func reportAndEnd(project: String) {
        let uuid = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: project)
        update.localizedCallerName = project
        provider.reportNewIncomingCall(with: uuid, update: update) { [provider] error in
            Log.call.notice("不正な着信の報告結果: \(error?.localizedDescription ?? "成功", privacy: .public)")
            provider.reportCall(with: uuid, endedAt: nil, reason: .failed)
        }
    }

    private func missCall(uuid: UUID) {
        guard callUUID == uuid, socket == nil else { return }
        Log.call.notice("着信に応答しないまま時間切れになりました")
        provider.reportCall(with: uuid, endedAt: nil, reason: .unanswered)
        reset()
    }

    // MARK: 状態

    private func begin(uuid: UUID, session: String, project: String) {
        callUUID = uuid
        sessionId = session
        self.project = project
        startedAt = nil
        captions = []
        permissions.removeAll()
        permissionsChanged()
        isMuted = false
    }

    private func reset() {
        missedTask?.cancel()
        missedTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        audio.stop()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        callUUID = nil
        sessionId = nil
        project = nil
        startedAt = nil
        permissions.removeAll()
        permissionsChanged()
    }

    private func fail(_ message: String, uuid: UUID) {
        guard callUUID == uuid else { return }
        Log.call.error("通話を失敗として終えます: \(message, privacy: .public)")
        errorMessage = message
        provider.reportCall(with: uuid, endedAt: nil, reason: .failed)
        reset()
    }

    // MARK: WebSocket

    private func connect() {
        guard let sessionId, let uuid = callUUID, socket == nil else { return }
        do {
            let task = try api.callSocket(session: sessionId)
            socket = task
            Log.socket.notice("WebSocket に接続します")
            task.resume()
            startedAt = Date()
            receiveTask = Task { [weak self] in await self?.receive(task, uuid: uuid) }
        } catch {
            fail("通話に接続できません: \(error)", uuid: uuid)
        }
    }

    private func receive(_ task: URLSessionWebSocketTask, uuid: UUID) async {
        do {
            while !Task.isCancelled {
                switch try await task.receive() {
                case let .string(text):
                    handle(text)
                case let .data(data):
                    do { try audio.play(data) } catch {
                        Log.audio.error("音声を再生できません: \(String(describing: error), privacy: .public)")
                        fail("音声を再生できません: \(error)", uuid: uuid)
                    }
                @unknown default:
                    break
                }
            }
        } catch {
            guard callUUID == uuid else { return }
            let reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
            Log.socket.error("WebSocket が切れました: code \(task.closeCode.rawValue) 理由 \(reason ?? "なし", privacy: .public) \(error.localizedDescription, privacy: .public)")
            if task.closeCode == .normalClosure {
                if let reason, !reason.isEmpty { errorMessage = reason }
                provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
                reset()
            } else {
                fail("通話が切れました: \(reason ?? error.localizedDescription)", uuid: uuid)
            }
        }
    }

    private func handle(_ text: String) {
        guard let message = try? JSONDecoder().decode(RelayMessage.self, from: Data(text.utf8)) else { return }
        switch message {
        case let .caption(speaker, text):
            captions.append(CaptionLine(speaker: speaker, text: text))
            if captions.count > Self.maxCaptions { captions.removeFirst(captions.count - Self.maxCaptions) }
        case .flush:
            audio.flush()
        case let .permission(requestId, toolName, description, inputPreview):
            permissions.add(PermissionPrompt(requestId: requestId, toolName: toolName,
                                             description: description, inputPreview: inputPreview), now: Date())
            permissionsChanged()
        case let .permissionClosed(requestId):
            permissions.remove(requestId: requestId, now: Date())
            permissionsChanged()
        }
    }

    private func send(_ message: WatchMessage) {
        guard let socket, let data = try? JSONEncoder().encode(message) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard let error else { return }
            Log.socket.error("WebSocket へ送信できません: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self?.errorMessage = "送信できません: \(error.localizedDescription)" }
        }
    }

    // MARK: CXProviderDelegate

    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            Log.call.notice("providerDidReset")
            reset()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            guard callUUID == action.callUUID else { return action.fail() }
            Log.call.notice("CXStartCallAction")
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
            connect()
            provider.reportOutgoingCall(with: action.callUUID, connectedAt: nil)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            guard callUUID == action.callUUID else { return action.fail() }
            Log.call.notice("CXAnswerCallAction")
            missedTask?.cancel()
            connect()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            Log.call.notice("CXEndCallAction")
            if callUUID == action.callUUID { reset() }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            Log.call.notice("didActivate")
            guard let socket, let uuid = callUUID else { return }
            do {
                try audio.start { data in socket.send(.data(data)) { _ in } } // 送れなければ受信側が切断を検出する
            } catch CallAudioError.noInput {
                // 通話は続ける（受話はできる）。送話できないことを画面に出す。
                errorMessage = "マイクが使えないため、話しても届きません"
            } catch {
                Log.audio.error("音声エンジンを開始できません: \(String(describing: error), privacy: .public)")
                fail("音声を開始できません: \(error)", uuid: uuid)
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            Log.call.notice("didDeactivate")
            audio.stop()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            isMuted = action.isMuted
            audio.isMuted = action.isMuted
            action.fulfill()
        }
    }
}
