import ClaudeCallKit
import Foundation

/// 登録表に起きた出来事。通話中のセッションの分は通話に伝える。
enum SessionEvent: Sendable {
    case promptSubmitted(session: String)
    case stopped(session: String, text: String?, closedPermissions: [String])
    case permissionRequested(session: String, SessionRegistry.PendingPermission)
    case registered(session: String)
    case ended(session: String)

    var session: String {
        switch self {
        case let .promptSubmitted(session), let .stopped(session, _, _), let .permissionRequested(session, _),
            let .registered(session), let .ended(session):
            session
        }
    }
}

/// 通話で使う音声認識（実体は `SpeechRecognizer`）。
protocol CallRecognizer: Sendable {
    var events: AsyncStream<UtteranceEvent> { get }
    func append(_ data: Data) async throws
    func finish() async throws -> String?
}

extension SpeechRecognizer: CallRecognizer {}

/// 通話で使う音声合成（実体は `SpeechSynthesizer`）。
protocol CallSynthesizer: Sendable {
    func synthesize(_ text: String) async throws -> Data
}

extension SpeechSynthesizer: CallSynthesizer {}

/// 通話 1 本。認識・合成・待機音とセッション（チャネル・フック）を結ぶ。
/// 状態の変更は 1 本の入力の列を順に処理する 1 つのタスクだけが行う。
final class CallController: @unchecked Sendable {
    private enum Input {
        case audio(Data)
        case watch(String)
        case recognizer(UtteranceEvent)
        case session(SessionEvent)
        /// 別のセッションの出来事（プロジェクト名）。
        case other(String)
        case hangup
    }

    /// 読み上げの音声を Watch へ送る 1 メッセージの大きさ（1 秒分）。
    private static let chunkBytes = 32_000

    let sessionID: String
    var heldCount: Int { heldResponses.count }
    private let peer: WebSocketPeer
    private let registry: SessionRegistry
    private let synthesizer: CallSynthesizer
    private let toneInterval: TimeInterval
    private let heldResponses: [String]
    private let makeRecognizer: @Sendable () async throws -> CallRecognizer
    private let onFinish: @Sendable (CallController) -> Void

    private let inputs: AsyncStream<Input>.Continuation
    private let inputStream: AsyncStream<Input>
    private let speech: AsyncStream<(generation: Int, text: String)>.Continuation
    private let speechStream: AsyncStream<(generation: Int, text: String)>
    /// `flush` のたびに進む。古い世代の読み上げは捨てる。
    private let generation = Locked(0)
    private var tone: Task<Void, Never>?

    init(sessionID: String, peer: WebSocketPeer, registry: SessionRegistry, synthesizer: CallSynthesizer,
         toneInterval: TimeInterval, heldResponses: [String],
         makeRecognizer: @escaping @Sendable () async throws -> CallRecognizer,
         onFinish: @escaping @Sendable (CallController) -> Void)
    {
        self.sessionID = sessionID
        self.peer = peer
        self.registry = registry
        self.synthesizer = synthesizer
        self.toneInterval = toneInterval
        self.heldResponses = heldResponses
        self.makeRecognizer = makeRecognizer
        self.onFinish = onFinish
        (inputStream, inputs) = AsyncStream<Input>.makeStream()
        (speechStream, speech) = AsyncStream<(generation: Int, text: String)>.makeStream()
        let inputs = inputs
        peer.onBinary = { inputs.yield(.audio($0)) }
        peer.onText = { inputs.yield(.watch($0)) }
        peer.onClose = { inputs.yield(.hangup) }
    }

    func start() {
        Task { await run() }
    }

    func handle(_ event: SessionEvent) {
        inputs.yield(.session(event))
    }

    /// 別のセッションに出来事があったことを短く告げる（本文は読まない）。
    func announceOther(project: String) {
        inputs.yield(.other(project))
    }

    // MARK: 通話の流れ

    private func run() async {
        let recognizer: CallRecognizer
        do {
            recognizer = try await makeRecognizer()
        } catch {
            Self.log("音声認識を始められません: \(error)")
            peer.close(code: 1011, reason: "音声認識を始められません")
            finish()
            return
        }
        let speaker = Task { await speak() }
        let forwarder = Task { [inputs] in
            for await event in recognizer.events { inputs.yield(.recognizer(event)) }
        }
        greet()
        loop: for await input in inputStream {
            switch input {
            case let .audio(data):
                do { try await recognizer.append(data) } catch { Self.log("音声を認識器へ渡せません: \(error)") }
            case let .watch(text):
                receive(watch: text)
            case let .recognizer(.utterance(text)):
                deliver(text)
            case .recognizer(.speechStarted):
                stopTone()
                flush()
            case let .session(event):
                handle(session: event)
            case let .other(project):
                say("\(project)から通知があります")
            case .hangup:
                break loop
            }
        }
        stopTone()
        speech.finish()
        speaker.cancel()
        // 認識途中の発話は確定させて送る。Claude には切ったことを伝えない。
        do {
            if let rest = try await recognizer.finish() { deliver(rest) }
        } catch {
            Self.log("認識途中の発話を確定できません: \(error)")
        }
        stopTone()
        forwarder.cancel()
        finish()
    }

    private func finish() {
        peer.close()
        onFinish(self)
    }

    private func greet() {
        guard let session = registry.session(id: sessionID) else {
            peer.close(code: 1000, reason: "セッションが終了しました")
            return
        }
        say(session.project)
        for text in heldResponses {
            send(.caption(speaker: .claude, text: text))
            say(text)
        }
        session.permissions.forEach(announce)
        if session.busy {
            say("作業中です")
            if session.permissions.isEmpty { startTone() }
        }
    }

    private func handle(session event: SessionEvent) {
        switch event {
        case .promptSubmitted, .registered:
            break
        case let .stopped(_, text, closed):
            stopTone()
            closed.forEach { send(.permissionClosed(requestId: $0)) }
            let formatted = SpeechText.format(text ?? "")
            if !formatted.isEmpty {
                send(.caption(speaker: .claude, text: formatted))
                say(formatted)
            }
        case let .permissionRequested(_, permission):
            stopTone()
            announce(permission)
        case .ended:
            peer.close(code: 1000, reason: "セッションが終了しました")
        }
    }

    /// 認識した発話をセッションへ届ける。作業中なら、キューに入ることを伝える。
    private func deliver(_ text: String) {
        guard let session = registry.session(id: sessionID) else { return }
        EventLog.write("発話確定: \(EventLog.preview(text))")
        send(.caption(speaker: .user, text: text))
        registry.update(id: sessionID) { $0.busy = true }
        session.connection.send(.utterance(text))
        if session.busy { say("作業が終わったら伝えます") }
        startTone()
    }

    private func receive(watch text: String) {
        guard let message = try? JSONDecoder().decode(WatchMessage.self, from: Data(text.utf8)) else {
            Self.log("Watch のメッセージを解釈できません")
            return
        }
        switch message {
        case let .permissionDecision(requestId, behavior):
            guard PermissionRequestID.isValid(requestId),
                registry.removePermission(requestId: requestId, sessionID: sessionID),
                let session = registry.session(id: sessionID)
            else {
                EventLog.write("許可の答えを破棄: 保留中ではありません（\(requestId)）")
                return
            }
            EventLog.write("許可の答え: \(behavior.rawValue)（\(requestId)）")
            session.connection.send(.permissionAnswer(requestId: requestId, behavior: behavior.rawValue))
            if session.busy { startTone() }
        }
    }

    private func announce(_ permission: SessionRegistry.PendingPermission) {
        send(.permission(requestId: permission.requestId, toolName: permission.toolName,
                         description: permission.description, inputPreview: permission.inputPreview))
        say("許可の依頼です。\(permission.toolName)。\(permission.description)")
    }

    // MARK: Watch への出力

    private func send(_ message: RelayMessage) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        peer.sendText(String(decoding: data, as: UTF8.self))
    }

    /// 読み上げと読み上げ待ちを捨てる。
    private func flush() {
        generation.set(generation.get() + 1)
        EventLog.write("割り込み: 読み上げを止めました")
        send(.flush)
    }

    private func say(_ text: String) {
        speech.yield((generation.get(), text))
    }

    private func speak() async {
        for await (queued, text) in speechStream {
            guard queued == generation.get() else { continue }
            do {
                EventLog.write("読み上げ開始: \(text.count) 文字")
                let pcm = try await synthesizer.synthesize(text)
                var offset = 0
                while offset < pcm.count, queued == generation.get() {
                    let end = min(offset + Self.chunkBytes, pcm.count)
                    peer.sendBinary(pcm.subdata(in: offset..<end))
                    offset = end
                }
            } catch {
                Self.log("読み上げの音声を作れません: \(error)")
            }
        }
    }

    private func startTone() {
        guard tone == nil else { return }
        let peer = peer
        let interval = toneInterval
        tone = Task {
            while !Task.isCancelled {
                peer.sendBinary(WaitTone.pcm)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func stopTone() {
        tone?.cancel()
        tone = nil
    }

    private static func log(_ text: String) {
        EventLog.write("通話: \(text)")
    }
}

/// 通話を 1 本だけ持つ。セッションの出来事を保留の判断と通話へ回す。
final class CallHub: @unchecked Sendable {
    private let registry: SessionRegistry
    private let switchboard: Switchboard
    private let synthesizer: CallSynthesizer
    private let toneInterval: TimeInterval
    private let makeRecognizer: @Sendable () async throws -> CallRecognizer
    /// 出来事の振り分けと通話の開始・終了を 1 つずつ行う（出来事が保留と通話の両方に入らないようにする）。
    private let lock = NSLock()
    private var current: CallController?

    init(registry: SessionRegistry, switchboard: Switchboard, synthesizer: CallSynthesizer,
         toneInterval: TimeInterval = WaitTone.interval,
         makeRecognizer: @escaping @Sendable () async throws -> CallRecognizer)
    {
        self.registry = registry
        self.switchboard = switchboard
        self.synthesizer = synthesizer
        self.toneInterval = toneInterval
        self.makeRecognizer = makeRecognizer
    }

    func startCall(sessionID: String, peer: WebSocketPeer) {
        lock.withLock {
            let controller = CallController(
                sessionID: sessionID, peer: peer, registry: registry, synthesizer: synthesizer,
                toneInterval: toneInterval, heldResponses: switchboard.callStarted(session: sessionID),
                makeRecognizer: makeRecognizer,
                onFinish: { [self] controller in
                    lock.withLock {
                        if current === controller {
                            EventLog.write("通話終了: \(registry.session(id: controller.sessionID)?.project ?? "（セッション終了済み）")")
                            current = nil
                            switchboard.callEnded()
                        }
                    }
                })
            current = controller
            EventLog.write("通話開始: \(registry.session(id: sessionID)?.project ?? "")、保留していた応答 \(controller.heldCount) 件")
            controller.start()
        }
    }

    func handle(_ event: SessionEvent) {
        lock.withLock {
            switchboard.handle(event)
            guard let controller = current else { return }
            if controller.sessionID == event.session {
                controller.handle(event)
                return
            }
            let notable: Bool
            switch event {
            case let .stopped(_, text, _): notable = !SpeechText.format(text ?? "").isEmpty
            case .permissionRequested: notable = true
            case .promptSubmitted, .registered, .ended: notable = false
            }
            if notable, let project = registry.session(id: event.session)?.project {
                controller.announceOther(project: project)
            }
        }
    }
}
